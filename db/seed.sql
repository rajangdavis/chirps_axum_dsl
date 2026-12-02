BEGIN;

WITH RECURSIVE seq(n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM seq WHERE n < 10
)
INSERT OR REPLACE INTO authors (id, username, created_at, updated_at)
SELECT n, 'author' || n, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z'
FROM seq;

WITH RECURSIVE seq(n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM seq WHERE n < 200
)
INSERT OR REPLACE INTO chirps (id, text, author_id, created_at, updated_at)
SELECT n, 'Chirp ' || n, ((n - 1) % 10) + 1, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z'
FROM seq;

COMMIT;
