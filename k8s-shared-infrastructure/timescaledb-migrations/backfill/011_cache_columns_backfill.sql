-- One-time backfill for 011_event_metrics_cache_1h.sql (AIQG-116).
--
-- NOT a migration: it lives outside the migrations directory so the migrate
-- Job, which re-runs every file there, never runs it. Run it by hand, and
-- only AFTER both writers of the new columns are deployed:
--   * tas-spark-jobs 0.6.0 (the aggregator maps the cache fields), and
--   * aiqg-dashboard-be 0.50.0 (the simulator writes them the same way).
-- A row an older writer inserts after this script has passed its hour has no
-- cache columns and the rollup would undercount it. The script refuses to
-- record its marker if it sees such a row in the last 30 minutes; a re-run
-- after the deploys fixes any it missed.
--
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c 'psql -U "$POSTGRES_USER" -d tas_events' < 011_cache_columns_backfill.sql
--
-- Do not run it inside a transaction (no psql -1): phase 1 commits per hour
-- and refresh_continuous_aggregate refuses a transaction block.
--
-- WHAT IT DOES
--  1. Fills, hour by hour, from raw->'data':
--     a. the cache_* columns (011 / tas-spark-jobs 004), on every row whose
--        raw carries the field and whose column is still NULL;
--     b. the cost-decomposition columns (tas-spark-jobs 002) on rows written
--        before 002 existed: 19,243 rows, 2026-08-27 .. 2026-10-07, measured
--        2026-11-30 (0 of them break 002's bound CHECK). Once they are filled,
--        QueryProjectedSavings stops parsing raw on every row to find the
--        decomposed ones, which is what made it slow.
--     COALESCE(column, raw) throughout, so a value already in a column is
--     never overwritten.
--  2. Refreshes event_metrics_cache_1h one UTC day at a time from the start of
--     the oldest raw chunk to the last whole hour.
--  3. Refreshes the other rollups over the same days. Their values do not
--     change (none of them reads a column this script writes), but every
--     UPDATE in phase 1 left an invalidation on them for its hour. A pending
--     invalidation is harmless while the raw rows exist and destructive
--     after retention drops them: whoever next refreshes that hour would
--     recompute it from nothing (006's trap). Clearing them now, while raw is
--     still there, recomputes only the invalidated hours, from the same rows.
--     Skip with:  psql -v skip_other_rollups=1 ...
--  4. Records event_metrics_cache_columns and
--     event_metrics_decomposition_columns in aiqg.backfill_status. Only then
--     does aiqg-dashboard-be read the columns and the rollup; until then it
--     keeps the raw path, so the numbers never go through a half-filled state.
--
-- Idempotent: a re-run updates no rows (every condition requires a NULL
-- column the raw value would fill), its refreshes are no-ops, and the marker
-- rows are upserted.
--
-- Measured on a copy (timescale 2.13.0-pg15, 158k rows): see the AIQG-116 PR.
-- Phase 1 rewrites about 190k row versions, so the hypertable grows by about
-- that many rows' worth (~0.3 GB) until autovacuum reclaims them.

\set ON_ERROR_STOP 1

SELECT min(range_start) AS raw_start
  FROM timescaledb_information.chunks
 WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics' \gset

\echo phase 1: filling columns hour by hour from :raw_start

DO $$
DECLARE
  h        timestamptz;
  stop     timestamptz := date_trunc('hour', now()) + INTERVAL '1 hour';
  n        bigint;
  n_cache  bigint := 0;
  n_decomp bigint := 0;
BEGIN
  SELECT min(range_start) INTO h
    FROM timescaledb_information.chunks
   WHERE hypertable_schema = 'aiqg' AND hypertable_name = 'event_metrics';
  WHILE h < stop LOOP
    UPDATE aiqg.event_metrics SET
        cache_state                   = COALESCE(cache_state,                   raw->'data'->>'cache_state'),
        cache_key_hash                = COALESCE(cache_key_hash,                raw->'data'->>'cache_key_hash'),
        cache_saved_prompt_tokens     = COALESCE(cache_saved_prompt_tokens,     (raw->'data'->>'cache_saved_prompt_tokens')::int),
        cache_saved_completion_tokens = COALESCE(cache_saved_completion_tokens, (raw->'data'->>'cache_saved_completion_tokens')::int),
        cache_saved_cost_usd          = COALESCE(cache_saved_cost_usd,          (raw->'data'->>'cache_saved_cost_usd')::float8),
        cache_similarity              = COALESCE(cache_similarity,              (raw->'data'->>'cache_similarity')::float8),
        cache_threshold               = COALESCE(cache_threshold,               (raw->'data'->>'cache_threshold')::float8)
     WHERE time >= h AND time < h + INTERVAL '1 hour'
       AND (   (cache_state                   IS NULL AND raw->'data' ? 'cache_state')
            OR (cache_key_hash                IS NULL AND raw->'data' ? 'cache_key_hash')
            OR (cache_saved_prompt_tokens     IS NULL AND raw->'data' ? 'cache_saved_prompt_tokens')
            OR (cache_saved_completion_tokens IS NULL AND raw->'data' ? 'cache_saved_completion_tokens')
            OR (cache_saved_cost_usd          IS NULL AND raw->'data' ? 'cache_saved_cost_usd')
            OR (cache_similarity              IS NULL AND raw->'data' ? 'cache_similarity')
            OR (cache_threshold               IS NULL AND raw->'data' ? 'cache_threshold'));
    GET DIAGNOSTICS n = ROW_COUNT;
    n_cache := n_cache + n;

    UPDATE aiqg.event_metrics SET
        reduction_mode                     = COALESCE(reduction_mode,                     raw->'data'->'token_accounting'->>'reduction_mode'),
        projected_direct_payload_waste_usd = COALESCE(projected_direct_payload_waste_usd, (raw->'data'->'token_accounting'->>'projected_direct_payload_waste_usd')::float8),
        projected_reduction_relevance_usd  = COALESCE(projected_reduction_relevance_usd,  (raw->'data'->'token_accounting'->>'projected_reduction_relevance_usd')::float8),
        projected_reduction_slm_usd        = COALESCE(projected_reduction_slm_usd,        (raw->'data'->'token_accounting'->>'projected_reduction_slm_usd')::float8),
        projected_reduction_combined_usd   = COALESCE(projected_reduction_combined_usd,   (raw->'data'->'token_accounting'->>'projected_reduction_combined_usd')::float8),
        induced_output_waste_estimated_usd = COALESCE(induced_output_waste_estimated_usd, (raw->'data'->'token_accounting'->>'induced_output_waste_estimated_usd')::float8),
        genuine_post_model_waste_usd       = COALESCE(genuine_post_model_waste_usd,       (raw->'data'->'token_accounting'->>'genuine_post_model_waste_usd')::float8),
        context_efficiency_ratio           = COALESCE(context_efficiency_ratio,           (raw->'data'->'token_accounting'->>'context_efficiency_ratio')::float8)
     WHERE time >= h AND time < h + INTERVAL '1 hour'
       AND reduction_mode IS NULL
       AND raw->'data'->'token_accounting'->>'reduction_mode' IS NOT NULL;
    GET DIAGNOSTICS n = ROW_COUNT;
    n_decomp := n_decomp + n;

    COMMIT;
    IF h = date_trunc('day', h) THEN
      RAISE NOTICE '% done: % cache rows, % decomposition rows so far', h::date, n_cache, n_decomp;
    END IF;
    h := h + INTERVAL '1 hour';
  END LOOP;
  RAISE NOTICE 'phase 1 complete: % cache rows, % decomposition rows updated', n_cache, n_decomp;
  -- The counts go into the marker rows in phase 4 (a temp table is per
  -- session, so it survives the COMMITs).
  CREATE TEMP TABLE IF NOT EXISTS aiqg116_backfill_counts (cache bigint, decomp bigint);
  TRUNCATE aiqg116_backfill_counts;
  INSERT INTO aiqg116_backfill_counts VALUES (n_cache, n_decomp);
  COMMIT;
END $$;

\echo phase 2: refreshing aiqg.event_metrics_cache_1h one day per call

SELECT format('CALL refresh_continuous_aggregate(%L, %L::timestamptz, %L::timestamptz)',
              'aiqg.event_metrics_cache_1h', d, LEAST(d + INTERVAL '1 day', date_trunc('hour', now())))
  FROM generate_series(:'raw_start'::timestamptz, date_trunc('hour', now()) - INTERVAL '1 hour', INTERVAL '1 day') AS d
\gexec

\if :{?skip_other_rollups}
\echo phase 3: skipped (skip_other_rollups set)
\else
\echo phase 3: clearing phase 1 invalidations on the other rollups, one day per call
-- Minute rollup first: event_metrics_1h is built from it. Only rollups that
-- exist are refreshed (actor_counts_1h arrives with 010).
SELECT format('CALL refresh_continuous_aggregate(%L, %L::timestamptz, %L::timestamptz)',
              v.view, d, LEAST(d + INTERVAL '1 day', date_trunc(v.unit, now())))
  FROM generate_series(:'raw_start'::timestamptz, date_trunc('hour', now()) - INTERVAL '1 hour', INTERVAL '1 day') AS d
  CROSS JOIN (VALUES (1, 'aiqg.event_metrics_1m', 'minute'), (2, 'aiqg.event_metrics_1h', 'hour'),
                     (3, 'aiqg.event_metrics_model_1h', 'hour'), (4, 'aiqg.event_metrics_actor_1h', 'hour'),
                     (5, 'aiqg.event_metrics_actor_counts_1h', 'hour')) AS v(ord, view, unit)
 WHERE to_regclass(v.view) IS NOT NULL
 ORDER BY d, v.ord
\gexec
\endif

\echo phase 4: checking for rows an old writer left without columns

DO $$
DECLARE stale bigint;
BEGIN
  SELECT count(*) INTO stale FROM aiqg.event_metrics
   WHERE time > now() - INTERVAL '30 minutes'
     AND cache_state IS NULL AND raw->'data' ? 'cache_state';
  IF stale > 0 THEN
    RAISE EXCEPTION '% rows from the last 30 minutes have cache_state in raw but not in the column: a writer older than tas-spark-jobs 0.6.0 / aiqg-dashboard-be 0.50.0 is still running. Deploy them, re-run this script. Marker NOT recorded.', stale;
  END IF;
END $$;

INSERT INTO aiqg.backfill_status (name, covered_from, covered_to, rows_updated, note)
SELECT 'event_metrics_cache_columns', :'raw_start'::timestamptz, now(), cache,
       'AIQG-116: cache_* filled from raw; event_metrics_cache_1h refreshed'
  FROM aiqg116_backfill_counts
ON CONFLICT (name) DO UPDATE SET completed_at = now(), covered_from = EXCLUDED.covered_from,
       covered_to = EXCLUDED.covered_to, rows_updated = aiqg.backfill_status.rows_updated + EXCLUDED.rows_updated, note = EXCLUDED.note;

INSERT INTO aiqg.backfill_status (name, covered_from, covered_to, rows_updated, note)
SELECT 'event_metrics_decomposition_columns', :'raw_start'::timestamptz, now(), decomp,
       'AIQG-116: tas-spark-jobs 002 columns filled from raw on pre-002 rows'
  FROM aiqg116_backfill_counts
ON CONFLICT (name) DO UPDATE SET completed_at = now(), covered_from = EXCLUDED.covered_from,
       covered_to = EXCLUDED.covered_to, rows_updated = aiqg.backfill_status.rows_updated + EXCLUDED.rows_updated, note = EXCLUDED.note;

SELECT * FROM aiqg.backfill_status ORDER BY name;
