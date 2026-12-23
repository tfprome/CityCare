# Databricks notebook source
# Step 1 of 3, bronze: one day's raw files, exactly as they came (#661126, Docs/data-pipeline.md).
# The manifest names the files. A rerun replaces that day's rows and touches no other day.

# COMMAND ----------

import json
from datetime import date

from pyspark.sql import functions as F

for name, default in [("date", ""), ("schema", "citycare")]:
    dbutils.widgets.text(name, default)
day = date.fromisoformat(dbutils.widgets.get("date")).isoformat()
schema = dbutils.widgets.get("schema")
if schema not in ("citycare", "citycare_test"):
    raise ValueError(f"Unknown schema '{schema}'")
db = f"workspace.{schema}"
volume = f"/Volumes/workspace/{schema}/raw"

# COMMAND ----------

manifest_path = f"{volume}/_manifest/date={day}/manifest_{day}.json"
try:
    with open(manifest_path) as f:
        manifest = json.load(f)
except FileNotFoundError:
    raise FileNotFoundError(f"{day}: no manifest in the volume: the extract has not delivered this day") from None

# COMMAND ----------

for table in ["appointments", "invoices"]:
    spark.sql(
        f"""CREATE TABLE IF NOT EXISTS {db}.bronze_{table}
            (extract_date DATE, source_file STRING, raw STRING)
            COMMENT 'Raw {table} as exported, one JSON document per row. Holds personal data: not for reports'"""
    )
    path = f"{volume}/{manifest[table]['file']}"
    rows = spark.read.text(path).select(
        F.lit(day).cast("date").alias("extract_date"),
        F.lit(path).alias("source_file"),
        F.col("value").alias("raw"),
    )
    rows.write.mode("overwrite").option("replaceWhere", f"extract_date = '{day}'").saveAsTable(f"{db}.bronze_{table}")
    loaded = spark.table(f"{db}.bronze_{table}").where(F.col("extract_date") == day).count()
    print(f"{day}: bronze_{table}: {loaded} rows from {path}")
