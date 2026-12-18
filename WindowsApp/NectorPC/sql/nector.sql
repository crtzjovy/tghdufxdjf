-- Nector database for MySQL 5.5.   Run:  mysql -u root -p < nector.sql
CREATE DATABASE IF NOT EXISTS nector DEFAULT CHARACTER SET utf8 COLLATE utf8_general_ci;
USE nector;

CREATE TABLE IF NOT EXISTS users (
  id          INT NOT NULL AUTO_INCREMENT,
  name        VARCHAR(100) NOT NULL,
  email       VARCHAR(190) NOT NULL,
  salt        VARCHAR(64)  NOT NULL,
  pass_hash   VARCHAR(128) NOT NULL,
  best_score  INT NOT NULL DEFAULT 0,
  created_at  DATETIME NOT NULL,
  PRIMARY KEY (id),
  UNIQUE KEY uq_users_email (email)
) ENGINE=InnoDB DEFAULT CHARSET=utf8;

CREATE TABLE IF NOT EXISTS lessons_done (
  user_id    INT NOT NULL,
  lesson_id  INT NOT NULL,
  PRIMARY KEY (user_id, lesson_id),
  CONSTRAINT fk_done_user FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8;

CREATE TABLE IF NOT EXISTS practical_checks (
  user_id    INT NOT NULL,
  check_key  VARCHAR(20) NOT NULL,
  PRIMARY KEY (user_id, check_key),
  CONSTRAINT fk_check_user FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8;

CREATE TABLE IF NOT EXISTS trades (
  id          INT NOT NULL AUTO_INCREMENT,
  user_id     INT NOT NULL,
  created_at  DATETIME NOT NULL,
  source      VARCHAR(40) NOT NULL,
  direction   VARCHAR(4)  NOT NULL,
  result      VARCHAR(4)  NULL,
  PRIMARY KEY (id),
  KEY ix_trades_user (user_id, id),
  CONSTRAINT fk_trade_user FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8;

-- The app logs in with this limited user (MySQL 5.5 creates it with GRANT).
-- Change the password here AND in Nector.exe.config.
GRANT SELECT, INSERT, UPDATE, DELETE ON nector.* TO 'nector'@'localhost' IDENTIFIED BY 'NectorPass_2013';
FLUSH PRIVILEGES;
