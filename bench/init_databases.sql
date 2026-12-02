-- Bootstrap isolated databases for head-to-head benchmarking on one shared MySQL 8.4 server:
--   - `chirps`       : chirps_axum_dsl (seeded by 02_seed.sql -> db/seed_mysql.sql)
--   - `chirper_rust` : upstream laravel-rust (migrated & seeded by `chirper-laravel-rust migrate --force`)

CREATE DATABASE IF NOT EXISTS `chirps`
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

CREATE DATABASE IF NOT EXISTS `chirper_rust`
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS 'chirps'@'%' IDENTIFIED BY 'chirps';
GRANT ALL PRIVILEGES ON `chirps`.* TO 'chirps'@'%';
GRANT ALL PRIVILEGES ON `chirper_rust`.* TO 'chirps'@'%';
FLUSH PRIVILEGES;
