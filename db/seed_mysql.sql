-- Idempotent MySQL 8.0/8.4 schema bootstrap & deterministic dataset seed
-- matching chirps_axum_dsl/db/seed.sql and laravel/laravel-framework-benchmarking-2026:
-- 10 authors (author1..author10) and 200 chirps (Chirp 1..Chirp 200).

CREATE TABLE IF NOT EXISTS `authors` (
  `id` BIGINT AUTO_INCREMENT PRIMARY KEY,
  `username` VARCHAR(255) NOT NULL,
  `created_at` VARCHAR(32) NOT NULL,
  `updated_at` VARCHAR(32) NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS `chirps` (
  `id` BIGINT AUTO_INCREMENT PRIMARY KEY,
  `text` TEXT NOT NULL,
  `author_id` BIGINT NOT NULL,
  `created_at` VARCHAR(32) NOT NULL,
  `updated_at` VARCHAR(32) NOT NULL,
  KEY `index_chirps_on_author_id` (`author_id`),
  FOREIGN KEY (`author_id`) REFERENCES `authors` (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

START TRANSACTION;

INSERT INTO `authors` (`id`, `username`, `created_at`, `updated_at`)
SELECT src.id, src.username, src.created_at, src.updated_at
FROM (
  WITH RECURSIVE seq(n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM seq WHERE n < 10
  )
  SELECT
    n AS id,
    CONCAT('author', n) AS username,
    '2026-01-01T00:00:00.000Z' AS created_at,
    '2026-01-01T00:00:00.000Z' AS updated_at
  FROM seq
) AS src
ON DUPLICATE KEY UPDATE
  `username` = src.username,
  `created_at` = src.created_at,
  `updated_at` = src.updated_at;

INSERT INTO `chirps` (`id`, `text`, `author_id`, `created_at`, `updated_at`)
SELECT src.id, src.text, src.author_id, src.created_at, src.updated_at
FROM (
  WITH RECURSIVE seq(n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM seq WHERE n < 200
  )
  SELECT
    n AS id,
    CONCAT('Chirp ', n) AS text,
    ((n - 1) % 10) + 1 AS author_id,
    '2026-01-01T00:00:00.000Z' AS created_at,
    '2026-01-01T00:00:00.000Z' AS updated_at
  FROM seq
) AS src
ON DUPLICATE KEY UPDATE
  `text` = src.text,
  `author_id` = src.author_id,
  `created_at` = src.created_at,
  `updated_at` = src.updated_at;

COMMIT;
