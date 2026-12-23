const mysql = require('mysql2/promise');
const { log } = require('./lib/logger');

const pool = mysql.createPool({
  uri: process.env.MYSQL_URI,
  waitForConnections: true,
  connectionLimit: 10,
  dateStrings: true,
  decimalNumbers: true,
  // MySQL 8.4 uses caching_sha2_password; without TLS the driver must fetch the server's RSA key.
  // Fine for local/dev networks. In production use TLS (MYSQL_SSL=true) and set this to false.
  allowPublicKeyRetrieval: process.env.MYSQL_ALLOW_PUBLIC_KEY_RETRIEVAL !== 'false',
  ssl: process.env.MYSQL_SSL === 'true' ? { rejectUnauthorized: process.env.MYSQL_SSL_REJECT_UNAUTHORIZED !== 'false' } : undefined,
});

const SCHEMA = [
  `CREATE TABLE IF NOT EXISTS invoices (
    id INT AUTO_INCREMENT PRIMARY KEY,
    invoice_number VARCHAR(32) NOT NULL UNIQUE,
    appointment_id INT NOT NULL UNIQUE,
    patient_user_id VARCHAR(64) NOT NULL,
    patient_name VARCHAR(120) NOT NULL,
    patient_email VARCHAR(160) NOT NULL,
    doctor_name VARCHAR(120) NOT NULL,
    specialty VARCHAR(80),
    service_date DATE NOT NULL,
    subtotal DECIMAL(10,2) NOT NULL,
    tax DECIMAL(10,2) NOT NULL,
    total DECIMAL(10,2) NOT NULL,
    status ENUM('unpaid','paid','void') NOT NULL DEFAULT 'unpaid',
    due_date DATE NOT NULL,
    paid_at DATETIME NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    INDEX idx_patient (patient_user_id),
    INDEX idx_status (status)
  ) ENGINE=InnoDB`,
  `CREATE TABLE IF NOT EXISTS invoice_items (
    id INT AUTO_INCREMENT PRIMARY KEY,
    invoice_id INT NOT NULL,
    description VARCHAR(255) NOT NULL,
    quantity INT NOT NULL DEFAULT 1,
    unit_price DECIMAL(10,2) NOT NULL,
    CONSTRAINT fk_item_invoice FOREIGN KEY (invoice_id) REFERENCES invoices(id) ON DELETE CASCADE
  ) ENGINE=InnoDB`,
  `CREATE TABLE IF NOT EXISTS payments (
    id INT AUTO_INCREMENT PRIMARY KEY,
    invoice_id INT NOT NULL,
    amount DECIMAL(10,2) NOT NULL,
    method ENUM('card','cash','insurance','mobile') NOT NULL,
    reference VARCHAR(64) NOT NULL,
    status ENUM('succeeded','failed') NOT NULL,
    failure_reason VARCHAR(255),
    received_by VARCHAR(20),
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_payment_invoice FOREIGN KEY (invoice_id) REFERENCES invoices(id),
    INDEX idx_invoice (invoice_id)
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
