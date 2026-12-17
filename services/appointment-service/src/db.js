const mysql = require('mysql2/promise');
const { log } = require('./lib/logger');

const pool = mysql.createPool({
  uri: process.env.MYSQL_URI,
  waitForConnections: true,
  connectionLimit: 10,
  dateStrings: true, // keep DATE/TIME as plain strings ("2026-12-01", "09:30:00")
  decimalNumbers: true,
  // MySQL 8.4 uses caching_sha2_password; without TLS the driver must fetch the server's RSA key.
  // Fine for local/dev networks. In production use TLS (MYSQL_SSL=true) and set this to false.
  allowPublicKeyRetrieval: process.env.MYSQL_ALLOW_PUBLIC_KEY_RETRIEVAL !== 'false',
  ssl: process.env.MYSQL_SSL === 'true' ? { rejectUnauthorized: process.env.MYSQL_SSL_REJECT_UNAUTHORIZED !== 'false' } : undefined,
});

const SCHEMA = [
  `CREATE TABLE IF NOT EXISTS doctors (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id VARCHAR(64) NOT NULL UNIQUE,
    name VARCHAR(120) NOT NULL,
    email VARCHAR(160) NOT NULL,
    specialty VARCHAR(80) NOT NULL,
    fee DECIMAL(10,2) NOT NULL DEFAULT 0,
    bio TEXT,
    work_start TIME NOT NULL DEFAULT '09:00:00',
    work_end TIME NOT NULL DEFAULT '17:00:00',
    slot_minutes INT NOT NULL DEFAULT 30,
    active TINYINT(1) NOT NULL DEFAULT 1,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_specialty (specialty)
  ) ENGINE=InnoDB`,
  `CREATE TABLE IF NOT EXISTS appointments (
    id INT AUTO_INCREMENT PRIMARY KEY,
    doctor_id INT NOT NULL,
    patient_user_id VARCHAR(64) NOT NULL,
    patient_name VARCHAR(120) NOT NULL,
    patient_email VARCHAR(160) NOT NULL,
    patient_mrn VARCHAR(40),
    appointment_date DATE NOT NULL,
    start_time TIME NOT NULL,
    end_time TIME NOT NULL,
    reason VARCHAR(255),
    status ENUM('booked','completed','cancelled','no_show') NOT NULL DEFAULT 'booked',
    diagnosis TEXT,
    prescription TEXT,
    notes TEXT,
    cancel_reason VARCHAR(255),
    cancelled_by VARCHAR(20),
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT fk_appt_doctor FOREIGN KEY (doctor_id) REFERENCES doctors(id),
    INDEX idx_doctor_date (doctor_id, appointment_date),
    INDEX idx_patient (patient_user_id),
    INDEX idx_status_date (status, appointment_date)
  ) ENGINE=InnoDB`,
];

async function init(retries = 30) {
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      for (const sql of SCHEMA) await pool.query(sql);
      log.info('[db] MySQL schema ready');
      return;
    } catch (err) {
      log.warn(`[db] MySQL not ready (${attempt}/${retries}): ${err.message}`);
      await new Promise((r) => setTimeout(r, 2000));
    }
  }
  throw new Error('Could not initialise MySQL');
}

module.exports = { pool, init };
