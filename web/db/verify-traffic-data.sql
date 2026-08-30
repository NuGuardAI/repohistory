-- Diagnostic queries to check GitHub traffic data (views/clones/paths/referrers)
-- for over/under-counting anomalies. Read-only — safe to run against production.
-- Run each block individually and eyeball the results; "0 rows" / empty result
-- means that check found nothing suspicious.

-- ============================================================
-- 1. Impossible values: unique visitors can never exceed total hits
--    for the same row. Any result here is definitely a bug.
-- ============================================================
SELECT 'views' AS table_name, repo_id, date, total, uniques FROM views WHERE uniques > total
UNION ALL
SELECT 'clones', repo_id, date, total, uniques FROM clones WHERE uniques > total
UNION ALL
SELECT 'paths', repo_id, date, total, uniques FROM paths WHERE uniques > total
UNION ALL
SELECT 'referrers', repo_id, date, total, uniques FROM referrers WHERE uniques > total;

-- ============================================================
-- 2. Negative counts — should be structurally impossible
--    (INTEGER NOT NULL DEFAULT 0), but confirms no bad manual
--    import ever slipped one in.
-- ============================================================
SELECT 'views' AS table_name, repo_id, date, total, uniques FROM views WHERE total < 0 OR uniques < 0
UNION ALL
SELECT 'clones', repo_id, date, total, uniques FROM clones WHERE total < 0 OR uniques < 0;

-- ============================================================
-- 3. Gaps in daily coverage — for each repo, days missing within
--    its own min..max date range in views/clones. A gap longer
--    than a few days means a cron cycle (or several) never wrote
--    data for that repo (undercounting risk: history silently lost).
-- ============================================================
WITH bounds AS (
  SELECT repo_id, MIN(date) AS min_date, MAX(date) AS max_date FROM views GROUP BY repo_id
),
expected AS (
  SELECT b.repo_id, gs::date AS date
  FROM bounds b, generate_series(b.min_date, b.max_date, interval '1 day') gs
)
SELECT e.repo_id, e.date AS missing_date
FROM expected e
LEFT JOIN views v ON v.repo_id = e.repo_id AND v.date = e.date
WHERE v.id IS NULL
ORDER BY e.repo_id, e.date;

-- Same check for clones:
WITH bounds AS (
  SELECT repo_id, MIN(date) AS min_date, MAX(date) AS max_date FROM clones GROUP BY repo_id
),
expected AS (
  SELECT b.repo_id, gs::date AS date
  FROM bounds b, generate_series(b.min_date, b.max_date, interval '1 day') gs
)
SELECT e.repo_id, e.date AS missing_date
FROM expected e
LEFT JOIN clones c ON c.repo_id = e.repo_id AND c.date = e.date
WHERE c.id IS NULL
ORDER BY e.repo_id, e.date;

-- ============================================================
-- 4. Confirm the UNIQUE(repo_id, date) constraint actually exists
--    in the live DB (schema.sql applies via idempotent
--    CREATE TABLE IF NOT EXISTS at boot, so a DB created before a
--    schema change could theoretically be missing it).
-- ============================================================
SELECT conrelid::regclass AS table_name, conname, pg_get_constraintdef(oid) AS definition
FROM pg_constraint
WHERE conrelid IN ('views'::regclass, 'clones'::regclass, 'paths'::regclass, 'referrers'::regclass)
  AND contype = 'u'
ORDER BY table_name;

-- ============================================================
-- 5. Suspicious drops — a day with total = 0 sandwiched between
--    two non-zero days for the same repo. Legitimate for a
--    genuinely idle repo, but worth a manual look if it appears
--    on an active one (could indicate a bad overwrite).
-- ============================================================
SELECT repo_id, date, total, uniques
FROM (
  SELECT
    repo_id, date, total, uniques,
    LAG(total) OVER (PARTITION BY repo_id ORDER BY date) AS prev_total,
    LEAD(total) OVER (PARTITION BY repo_id ORDER BY date) AS next_total
  FROM clones
) t
WHERE total = 0 AND prev_total > 0 AND next_total > 0
ORDER BY repo_id, date;

-- Same for views:
SELECT repo_id, date, total, uniques
FROM (
  SELECT
    repo_id, date, total, uniques,
    LAG(total) OVER (PARTITION BY repo_id ORDER BY date) AS prev_total,
    LEAD(total) OVER (PARTITION BY repo_id ORDER BY date) AS next_total
  FROM views
) t
WHERE total = 0 AND prev_total > 0 AND next_total > 0
ORDER BY repo_id, date;

-- ============================================================
-- 6. Quick per-repo summary to sanity-check row counts and totals
--    (compare eyeball totals against what GitHub's Insights >
--    Traffic page shows for the same repo, or a fresh
--    `gh api repos/{owner}/{repo}/traffic/clones` /
--    `gh api repos/{owner}/{repo}/traffic/views` call, for the
--    last 14 days — GitHub only exposes a 14-day rolling window,
--    so only the most recent 14 days are directly comparable).
-- ============================================================
SELECT
  repo_id,
  COUNT(*) AS days_recorded,
  MIN(date) AS earliest_date,
  MAX(date) AS latest_date,
  SUM(total) AS total_clones,
  SUM(uniques) AS total_unique_cloners
FROM clones
GROUP BY repo_id
ORDER BY repo_id;

SELECT
  repo_id,
  COUNT(*) AS days_recorded,
  MIN(date) AS earliest_date,
  MAX(date) AS latest_date,
  SUM(total) AS total_views,
  SUM(uniques) AS total_unique_visitors
FROM views
GROUP BY repo_id
ORDER BY repo_id;
