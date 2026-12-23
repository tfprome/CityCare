# Databricks notebook source
# Step 3 of 3, gold: the business report for one day, per doctor (#661126, Docs/data-pipeline.md).
# Every number belongs to the day it happened, read from its own time stamp:
#   booked                         created that day
#   completed, no_shows, cancelled recorded that day (these states are final, so updated_at is that moment)
#   revenue, invoices_paid         paid that day
#   unpaid_*, overdue_amount       open at the end of that day
# So a day gives the same numbers whether it is computed the next morning or rebuilt months later.

# COMMAND ----------

from datetime import date

for name, default in [("date", ""), ("schema", "citycare")]:
    dbutils.widgets.text(name, default)
day = date.fromisoformat(dbutils.widgets.get("date")).isoformat()
schema = dbutils.widgets.get("schema")
if schema not in ("citycare", "citycare_test"):
    raise ValueError(f"Unknown schema '{schema}'")
db = f"workspace.{schema}"

# COMMAND ----------

spark.sql(
    f"""CREATE TABLE IF NOT EXISTS {db}.gold_daily_report (
          report_date DATE, doctor_name STRING, specialty STRING,
          booked BIGINT, completed BIGINT, no_shows BIGINT, cancelled BIGINT,
          revenue DECIMAL(12,2), invoices_paid BIGINT,
          unpaid_invoices BIGINT, unpaid_amount DECIMAL(12,2), overdue_amount DECIMAL(12,2))
        COMMENT 'Daily business report per doctor. Business numbers only, no patient data'"""
)

report = spark.sql(
    f"""WITH d AS (SELECT DATE'{day}' AS day),
        a AS (
          SELECT doctor_name, specialty,
            count_if(to_date(created_at) = day) AS booked,
            count_if(status = 'completed' AND to_date(updated_at) = day) AS completed,
            count_if(status = 'no_show' AND to_date(updated_at) = day) AS no_shows,
            count_if(status = 'cancelled' AND to_date(updated_at) = day) AS cancelled
          FROM {db}.silver_appointments, d GROUP BY ALL),
        open AS (
          SELECT *, to_date(created_at) <= day
              AND NOT (status = 'paid' AND to_date(paid_at) <= day)
              AND NOT (status = 'void' AND to_date(updated_at) <= day) AS is_open,
            status = 'paid' AND to_date(paid_at) = day AS paid_today
          FROM {db}.silver_invoices, d),
        i AS (
          SELECT doctor_name, specialty,
            coalesce(sum(total) FILTER (WHERE paid_today), 0) AS revenue,
            count_if(paid_today) AS invoices_paid,
            count_if(is_open) AS unpaid_invoices,
            coalesce(sum(total) FILTER (WHERE is_open), 0) AS unpaid_amount,
            coalesce(sum(total) FILTER (WHERE is_open AND due_date < day), 0) AS overdue_amount
          FROM open GROUP BY ALL)
        SELECT DATE'{day}' AS report_date, doctor_name, specialty,
          coalesce(booked, 0) AS booked, coalesce(completed, 0) AS completed,
          coalesce(no_shows, 0) AS no_shows, coalesce(cancelled, 0) AS cancelled,
          CAST(coalesce(revenue, 0) AS DECIMAL(12,2)) AS revenue, coalesce(invoices_paid, 0) AS invoices_paid,
          coalesce(unpaid_invoices, 0) AS unpaid_invoices,
          CAST(coalesce(unpaid_amount, 0) AS DECIMAL(12,2)) AS unpaid_amount,
          CAST(coalesce(overdue_amount, 0) AS DECIMAL(12,2)) AS overdue_amount
        FROM a FULL OUTER JOIN i USING (doctor_name, specialty)"""
)
report.write.mode("overwrite").option("replaceWhere", f"report_date = '{day}'").saveAsTable(f"{db}.gold_daily_report")
rows = spark.sql(f"SELECT count(*) FROM {db}.gold_daily_report WHERE report_date = DATE'{day}'").first()[0]
print(f"{day}: {rows} doctors in the report")

# COMMAND ----------

# Tells the extract that this day is finished (k3s/prod/72-data-extract.yaml).
dbutils.fs.put(f"/Volumes/workspace/{schema}/raw/_done/{day}", "report ready", True)
