# Databricks notebook source
# Step 2 of 3, silver: clean one day, check it, then merge it (#661126, Docs/data-pipeline.md).
#   clean   fix types, keep one row per ID, drop every patient detail
#   check   the five data checks. Every result is kept in data_checks. If one fails, the run stops here:
#           silver and gold stay as they were, and the error names the day and the reason
#   merge   MERGE on the ID, only when the incoming row is at least as new: a rerun changes nothing, and
#           rerunning an old day never replaces newer data

# COMMAND ----------

import json
from datetime import date

from pyspark.sql import functions as F

for name, default in [("date", ""), ("schema", "citycare"), ("allow_empty_reason", ""), ("run_id", "")]:
    dbutils.widgets.text(name, default)
day = date.fromisoformat(dbutils.widgets.get("date")).isoformat()
schema = dbutils.widgets.get("schema")
allow_empty_reason = dbutils.widgets.get("allow_empty_reason").strip()
run_id = dbutils.widgets.get("run_id")
if schema not in ("citycare", "citycare_test"):
    raise ValueError(f"Unknown schema '{schema}'")
db = f"workspace.{schema}"

with open(f"/Volumes/workspace/{schema}/raw/_manifest/date={day}/manifest_{day}.json") as f:
    manifest = json.load(f)

# COMMAND ----------

# Clean. The column lists are the privacy rule: patient ID, name, email, MRN, visit reason and cancel
# reason are not in them, so they never reach silver. Doctor names stay: the report is per doctor.
# try_cast turns a value of the wrong type into NULL, which the "required" check then reports.
# Times are clinic local time (Asia/Dhaka), so they are kept without a time zone.
COLUMNS = {
    "appointments": {
        "id": "BIGINT", "doctor_id": "BIGINT", "doctor_name": "STRING", "specialty": "STRING",
        "appointment_date": "DATE", "status": "STRING", "cancelled_by": "STRING",
        "created_at": "TIMESTAMP_NTZ", "updated_at": "TIMESTAMP_NTZ",
    },
    "invoices": {
        "id": "BIGINT", "invoice_number": "STRING", "appointment_id": "BIGINT",
        "doctor_name": "STRING", "specialty": "STRING", "service_date": "DATE",
        "subtotal": "DECIMAL(10,2)", "tax": "DECIMAL(10,2)", "total": "DECIMAL(10,2)", "status": "STRING",
        "due_date": "DATE", "paid_at": "TIMESTAMP_NTZ", "created_at": "TIMESTAMP_NTZ", "updated_at": "TIMESTAMP_NTZ",
    },
}


def clean(table):
    columns = ",\n".join(
        f"try_cast(nullif(trim(get_json_object(raw, '$.{c}')), '') AS {t}) AS {c}" for c, t in COLUMNS[table].items()
    )
    return spark.sql(
        f"""SELECT * FROM (SELECT {columns} FROM {db}.bronze_{table} WHERE extract_date = DATE'{day}')
            QUALIFY row_number() OVER (PARTITION BY id ORDER BY updated_at DESC, status) = 1"""
    )


for table in COLUMNS:
    clean(table).createOrReplaceTempView(f"new_{table}")

# COMMAND ----------

a = spark.sql(
    f"""SELECT count(*) AS n,
          count_if(id IS NULL OR doctor_id IS NULL OR doctor_name IS NULL OR specialty IS NULL
            OR appointment_date IS NULL OR status IS NULL OR created_at IS NULL OR updated_at IS NULL) AS missing,
          count_if(status NOT IN ('booked', 'completed', 'cancelled', 'no_show')) AS bad_status,
          count_if(to_date(created_at) > DATE'{day}' OR updated_at < created_at
            OR updated_at > TIMESTAMP_NTZ'{manifest["extracted_at"]}') AS bad_time,
          count_if(to_date(created_at) = DATE'{day}') AS booked,
          (SELECT count(*) - count(DISTINCT get_json_object(raw, '$.id')) FROM {db}.bronze_appointments
            WHERE extract_date = DATE'{day}') AS repeated
        FROM new_appointments"""
).first()
i = spark.sql(
    f"""SELECT count(*) AS n,
          count_if(id IS NULL OR invoice_number IS NULL OR appointment_id IS NULL OR doctor_name IS NULL
            OR specialty IS NULL OR service_date IS NULL OR subtotal IS NULL OR tax IS NULL OR total IS NULL
            OR status IS NULL OR due_date IS NULL OR created_at IS NULL OR updated_at IS NULL) AS missing,
          count_if(status NOT IN ('unpaid', 'paid', 'void')) AS bad_status,
          count_if(subtotal < 0 OR tax < 0 OR total < 0) AS negative,
          count_if(subtotal + tax <> total) AS bad_sum,
          count_if((status = 'paid') <> (paid_at IS NOT NULL)) AS bad_paid,
          count_if(to_date(created_at) > DATE'{day}' OR updated_at < created_at
            OR greatest(updated_at, paid_at) > TIMESTAMP_NTZ'{manifest["extracted_at"]}') AS bad_time,
          count(*) - count(DISTINCT invoice_number) AS dup_number,
          count(*) - count(DISTINCT appointment_id) AS dup_appointment,
          coalesce(sum(total), 0) AS total,
          coalesce(sum(CASE WHEN status = 'paid' AND to_date(paid_at) = DATE'{day}' THEN total END), 0) AS paid_total,
          (SELECT count(*) - count(DISTINCT get_json_object(raw, '$.id')) FROM {db}.bronze_invoices
            WHERE extract_date = DATE'{day}') AS repeated
        FROM new_invoices"""
).first()
ma, mi = manifest["appointments"], manifest["invoices"]


def problems(found):
    """{description: count} -> 'description: count, ...' for the counts that are not 0."""
    return ", ".join(f"{what}: {n}" for what, n in found.items() if n)


def mismatch(pairs):
    return ", ".join(
        f"{what}: source {source}, loaded {loaded}"
        for what, source, loaded in pairs
        if round(float(source), 2) != round(float(loaded), 2)
    )


empty = ""
if a.n + i.n == 0 and not (allow_empty_reason or manifest.get("note")):
    empty = "no records, and no reason was given (rerun with allow_empty_reason if that is right)"
checks = [
    ("not_empty", empty, f"{a.n} appointments, {i.n} invoices. {allow_empty_reason or manifest.get('note') or ''}".strip()),
    ("no_duplicates",
     problems({"invoice numbers used twice": i.dup_number, "appointments invoiced twice": i.dup_appointment}),
     f"one row per ID; repeated raw rows removed: {a.repeated + i.repeated}"),
    ("required_fields", problems({"appointments with a missing or unreadable field": a.missing,
                                  "invoices with a missing or unreadable field": i.missing}), "all present"),
    ("values_make_sense",
     problems({"appointments with an unknown status": a.bad_status, "appointments with an impossible time": a.bad_time,
               "invoices with an unknown status": i.bad_status, "invoices with an impossible time": i.bad_time,
               "invoices with a negative amount": i.negative, "invoices where subtotal + tax is not the total": i.bad_sum,
               "invoices where status and payment date disagree": i.bad_paid}), "all in range"),
    ("totals_match",
     mismatch([("appointments", ma["rows"], a.n), ("invoices", mi["rows"], i.n), ("booked", ma["booked"], a.booked),
               ("invoice total", mi["total"], i.total), ("paid that day", mi["paid_total"], i.paid_total)]),
     f"rows, bookings and sums equal MySQL (invoices {i.total}, paid {i.paid_total})"),
]

# COMMAND ----------

results = [(day, run_id, name, not problem, problem or detail) for name, problem, detail in checks]
spark.sql(
    f"""CREATE TABLE IF NOT EXISTS {db}.data_checks
        (extract_date DATE, run_id STRING, check_name STRING, passed BOOLEAN, detail STRING, checked_at TIMESTAMP)
        COMMENT 'Every data check of every run'"""
)
(
    spark.createDataFrame(results, "extract_date STRING, run_id STRING, check_name STRING, passed BOOLEAN, detail STRING")
    .withColumn("extract_date", F.to_date("extract_date"))
    .withColumn("checked_at", F.current_timestamp())
    .write.mode("append").saveAsTable(f"{db}.data_checks")
)
for _, _, name, passed, detail in results:
    print(f"{day}: {'PASS' if passed else 'FAIL'} {name}: {detail}")

failed = [f"{name} ({detail})" for _, _, name, passed, detail in results if not passed]
if failed:
    raise Exception(f"{day}: data checks failed: {'; '.join(failed)}. The report was not updated.")

# COMMAND ----------

for table, columns in COLUMNS.items():
    spark.sql(
        f"""CREATE TABLE IF NOT EXISTS {db}.silver_{table}
            ({', '.join(f'{c} {t}' for c, t in columns.items())})
            COMMENT 'Clean {table}: one row per ID, the newest version, no patient details'"""
    )
    spark.sql(
        f"""MERGE INTO {db}.silver_{table} t USING new_{table} s ON t.id = s.id
            WHEN MATCHED AND s.updated_at >= t.updated_at THEN UPDATE SET *
            WHEN NOT MATCHED THEN INSERT *"""
    )
    print(f"{day}: silver_{table}: {spark.table(f'{db}.silver_{table}').count()} rows in total")
