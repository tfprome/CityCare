#!/bin/bash
# One database + one least-privilege user per MySQL-backed service.
# Run once by the mysql image's entrypoint, when the data directory is empty
# (mounted into /docker-entrypoint-initdb.d by docker-compose.yml).
# Passwords come only from the container environment (.env), never from this file.
# Same users and grants as the k3s DEV ConfigMap in k3s/dev/11-mysql.yaml.
#
# Talks to the temporary init server over its socket with the mysql client, so it works
# whether the entrypoint executes this file or sources it (a Windows-mounted file looks executable).

: "${MYSQL_ROOT_PASSWORD:?missing}" "${APPOINTMENT_DB_PASSWORD:?missing}" "${BILLING_DB_PASSWORD:?missing}"

MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql --protocol=socket -uroot <<SQL
CREATE DATABASE IF NOT EXISTS hcm_appointments CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS hcm_billing CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS 'appointment_svc'@'%' IDENTIFIED BY '${APPOINTMENT_DB_PASSWORD}';
GRANT ALL PRIVILEGES ON hcm_appointments.* TO 'appointment_svc'@'%';

CREATE USER IF NOT EXISTS 'billing_svc'@'%' IDENTIFIED BY '${BILLING_DB_PASSWORD}';
GRANT ALL PRIVILEGES ON hcm_billing.* TO 'billing_svc'@'%';

FLUSH PRIVILEGES;
SQL
