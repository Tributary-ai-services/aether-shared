-- AIQG-116: response-cache columns, the hourly caching rollup, and the
-- backfill marker the dashboard reads before trusting either.
--
-- THE PROBLEM. aiqg-dashboard-be's caching report (GET /reports/caching and
-- the Home Savings widget) read raw->'data'->>'cache_state' and the
-- cache_saved_* fields for every event in the window, because none of them
-- was a column. Measured 2026-11-30 on EV Motors (137,445 events, all inside
-- 7 days): QueryCachingReport 4.8 s warm, QueryProjectedSavings 6.7 s, Home at
-- 7d 15.2 s with each query just under its own 10 s budget.
--
-- 1. COLUMNS. The same ALTER as tas-spark-jobs migrations/004_cache_state_columns.sql,
--    verbatim. That repo owns the columns (its aggregator writes them); they
--    are repeated here because the rollup below reads them and this Job may
--    run before 004 is applied by hand. Whichever runs first creates them.
--    tas-spark-jobs tests/test_aiqg_schema.py checks the two lists match.
ALTER TABLE aiqg.event_metrics
  ADD COLUMN IF NOT EXISTS cache_state                    TEXT,
  ADD COLUMN IF NOT EXISTS cache_key_hash                 TEXT,
  ADD COLUMN IF NOT EXISTS cache_saved_prompt_tokens      INTEGER,
  ADD COLUMN IF NOT EXISTS cache_saved_completion_tokens  INTEGER,
  ADD COLUMN IF NOT EXISTS cache_saved_cost_usd           DOUBLE PRECISION,
  ADD COLUMN IF NOT EXISTS cache_similarity               DOUBLE PRECISION,
  ADD COLUMN IF NOT EXISTS cache_threshold                DOUBLE PRECISION;

-- 2. THE ROLLUP. One row per tenant-hour with every response-cache lever the
--    report shows, so the card reads at most a few hundred rows plus the
--    newest hour or two of raw. Sums, not averages, so they can be re-summed
--    over any window. The similarity percentiles are NOT here (a percentile
--    does not re-aggregate and there is no toolkit extension); the reader
--    computes them from raw semantic hits through the partial index below,
--    which is a few rows.
--
--    prompt_cache_read_* sum the token_accounting columns from tas-spark-jobs
--    003. Note: the raw-based report it replaces read
--    raw->'data'->>'cache_read_tokens', a path that never exists (the field
--    is inside token_accounting; 0 of 158,708 events had it on 2026-11-30),
--    so its prompt-cache lever was always 0.
--
--    It reads columns, so rows written before the columns existed contribute
--    nothing until backfill/011_cache_columns_backfill.sql fills them and
--    refreshes this aggregate. The dashboard reads it only after that script
--    has recorded its marker in aiqg.backfill_status (3, below).
CREATE MATERIALIZED VIEW IF NOT EXISTS aiqg.event_metrics_cache_1h
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 hour', time)                                                     AS bucket,
    tenant_id,
    count(*)                                                                        AS request_count,
    count(*) FILTER (WHERE cache_state = 'hit')                                     AS exact_hit_count,
    count(*) FILTER (WHERE cache_state = 'miss')                                    AS exact_miss_count,
    count(*) FILTER (WHERE cache_state = 'bypass')                                  AS exact_bypass_count,
    count(*) FILTER (WHERE cache_state = 'semantic_hit')                            AS semantic_hit_count,
    sum(cache_saved_cost_usd) FILTER (WHERE cache_state = 'hit')                    AS exact_saved_cost_usd,
    sum(COALESCE(cache_saved_prompt_tokens, 0)::bigint + COALESCE(cache_saved_completion_tokens, 0)::bigint)
        FILTER (WHERE cache_state = 'hit')                                          AS exact_saved_tokens,
    sum(cache_saved_cost_usd) FILTER (WHERE cache_state = 'semantic_hit')           AS semantic_saved_cost_usd,
    sum(COALESCE(cache_saved_prompt_tokens, 0)::bigint + COALESCE(cache_saved_completion_tokens, 0)::bigint)
        FILTER (WHERE cache_state = 'semantic_hit')                                 AS semantic_saved_tokens,
    sum(cache_read_tokens)                                                          AS prompt_cache_read_tokens,
    sum(cache_read_cost_usd)                                                        AS prompt_cache_read_cost_usd
FROM aiqg.event_metrics
GROUP BY time_bucket('1 hour', time), tenant_id
WITH NO DATA;

SELECT add_continuous_aggregate_policy('aiqg.event_metrics_cache_1h',
    start_offset      => INTERVAL '4 hours',
    end_offset        => INTERVAL '1 hour',
    schedule_interval => INTERVAL '5 minutes',
    if_not_exists     => TRUE
);

CREATE INDEX IF NOT EXISTS event_metrics_cache_1h_tenant_bucket
    ON aiqg.event_metrics_cache_1h (tenant_id, bucket DESC);

-- Semantic hits are rare (4 real and 816 simulated on 2026-11-30), so the
-- similarity percentiles read them row by row through this index instead of
-- the rollup. Built while cache_state is still all NULL it is empty, but
-- building it still scans each chunk once (about 0.5 GB on 2026-11-30) and
-- holds each chunk's lock while it does, which delays Spark's next insert by
-- that long.
CREATE INDEX IF NOT EXISTS event_metrics_semantic_hit_idx
    ON aiqg.event_metrics (tenant_id, "time" DESC)
    WHERE cache_state = 'semantic_hit';

-- 3. THE MARKER. A column backfill is not a migration (it is long, and the
--    migrate Job re-runs every file), so readers need to know when one has
--    finished. The backfill script inserts its row last, after filling the
--    columns and refreshing what depends on them; aiqg-dashboard-be reads the
--    columns and the rollup only for names it finds here, and the raw path
--    otherwise. Deleting a row sends the dashboard back to the raw path.
--
--    Names written by backfill/011_cache_columns_backfill.sql:
--      event_metrics_cache_columns          cache_* columns filled from raw,
--                                           event_metrics_cache_1h refreshed
--      event_metrics_decomposition_columns  the tas-spark-jobs 002 columns
--                                           filled on rows older than 002
CREATE TABLE IF NOT EXISTS aiqg.backfill_status (
    name          TEXT        PRIMARY KEY,
    completed_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    covered_from  TIMESTAMPTZ,
    covered_to    TIMESTAMPTZ,
    rows_updated  BIGINT,
    note          TEXT
);
