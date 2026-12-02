-- One database + one least-privilege user per MySQL-backed service.
CREATE DATABASE IF NOT EXISTS hcm_appointments CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS hcm_billing CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS 'appointment_svc'@'%' IDENTIFIED BY 'appointment_pw';
GRANT ALL PRIVILEGES ON hcm_appointments.* TO 'appointment_svc'@'%';

CREATE USER IF NOT EXISTS 'billing_svc'@'%' IDENTIFIED BY 'billing_pw';
GRANT ALL PRIVILEGES ON hcm_billing.* TO 'billing_svc'@'%';

FLUSH PRIVILEGES;
