# Databricks notebook source
# Data path test (WBS 1.4.2): read one day's raw files from the volume and show what arrived.
# Personal details are dropped before anything is displayed.
# The run's result (files, sizes, row counts) is returned with dbutils.notebook.exit, so
#   databricks jobs get-run-output <task_run_id>
# prints it as JSON for the evidence.

# COMMAND ----------

import json

dbutils.widgets.text("date", "")
day = dbutils.widgets.get("date")
if not day:
    raise ValueError("Job parameter 'date' (YYYY-MM-DD) is required")

base = "/Volumes/workspace/citycare/raw"
pii = ["patient_name", "patient_email", "patient_mrn"]

# COMMAND ----------

result = {"date": day, "volume": base, "files": {}, "counts": {}}

for table in ["appointments", "invoices"]:
    path = f"{base}/{table}/date={day}/"
    try:
        files = [f for f in dbutils.fs.ls(path) if not f.isDir()]
    except Exception as e:
        raise FileNotFoundError(f"No folder {path}: run data/scripts/extract.sh {day} first") from e
    if not files:
        raise FileNotFoundError(f"No files in {path}")

    result["files"][table] = [{"path": f.path.replace("dbfs:", ""), "bytes": f.size} for f in files]
    for f in result["files"][table]:
        print(f"{table}: {f['path']} ({f['bytes']} bytes)")

    df = spark.read.json(path)
    result["counts"][table] = 0 if not df.columns else df.count()
    print(f"{table} {day}: {result['counts'][table]} row(s) read")
    if result["counts"][table]:
        display(df.drop(*[c for c in pii if c in df.columns]).limit(10))

# COMMAND ----------

print(json.dumps(result, indent=2))
dbutils.notebook.exit(json.dumps(result))
