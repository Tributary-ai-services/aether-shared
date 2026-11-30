-- Run against a scratch database after 001..004, tas-spark-jobs/migrations/*.sql,
-- then 005..011:
--   psql -v ON_ERROR_STOP=1 -f 011_event_metrics_cache_1h.test.sql
-- Fails (RAISE EXCEPTION) on any mismatch. Money compared within 1e-9.
\set ON_ERROR_STOP 1
INSERT INTO aiqg.event_metrics (time, tenant_id, response_event_id, status, cache_state, cache_key_hash,
                                cache_saved_prompt_tokens, cache_saved_completion_tokens, cache_saved_cost_usd,
                                cache_similarity, cache_threshold, cache_read_tokens, cache_read_cost_usd)
VALUES
 ('2026-11-01 10:05+00', 't11a', 'k11-1', 'success', 'miss',         'h1', NULL, NULL, NULL,   NULL,  NULL, NULL,  NULL),
 ('2026-11-01 10:06+00', 't11a', 'k11-2', 'success', 'hit',          'h1', 400,  120,  0.0042, NULL,  NULL, NULL,  NULL),
 ('2026-11-01 10:07+00', 't11a', 'k11-3', 'success', 'hit',          'h1', NULL, NULL, NULL,   NULL,  NULL, NULL,  NULL),
 ('2026-11-01 10:08+00', 't11a', 'k11-4', 'success', 'semantic_hit', NULL, 300,  90,   0.0031, 0.962, 0.95, NULL,  NULL),
 ('2026-11-01 10:09+00', 't11a', 'k11-5', 'success', 'bypass',       NULL, NULL, NULL, NULL,   NULL,  NULL, NULL,  NULL),
 ('2026-11-01 10:10+00', 't11a', 'k11-6', 'success', NULL,           NULL, NULL, NULL, NULL,   NULL,  NULL, 68370, 0.013674),
 ('2026-11-01 11:10+00', 't11a', 'k11-7', 'success', 'hit',          'h2', 10,   NULL, 0.0001, NULL,  NULL, 1200,  0.00036),
 ('2026-11-01 10:15+00', 't11b', 'k11-8', 'success', 'miss',         NULL, NULL, NULL, NULL,   NULL,  NULL, NULL,  NULL);
CALL refresh_continuous_aggregate('aiqg.event_metrics_cache_1h', '2026-11-01', '2026-11-02');
DO $$
DECLARE r record; raw record; n int;
BEGIN
  SELECT count(*) INTO n FROM aiqg.event_metrics_cache_1h WHERE tenant_id IN ('t11a', 't11b') AND bucket >= '2026-11-01' AND bucket < '2026-11-02';
  IF n <> 3 THEN RAISE EXCEPTION 'rows = %, want 3 (t11a 10h, t11a 11h, t11b 10h)', n; END IF;
  SELECT * INTO r FROM aiqg.event_metrics_cache_1h WHERE tenant_id = 't11a' AND bucket = '2026-11-01 10:00+00';
  IF r.request_count <> 6 OR r.exact_hit_count <> 2 OR r.exact_miss_count <> 1 OR r.exact_bypass_count <> 1
     OR r.semantic_hit_count <> 1 OR abs(r.exact_saved_cost_usd - 0.0042) > 1e-9 OR r.exact_saved_tokens <> 520
     OR abs(r.semantic_saved_cost_usd - 0.0031) > 1e-9 OR r.semantic_saved_tokens <> 390
     OR r.prompt_cache_read_tokens <> 68370 OR abs(r.prompt_cache_read_cost_usd - 0.013674) > 1e-9 THEN
    RAISE EXCEPTION 't11a 10h row wrong: %', r; END IF;
  -- Every lever summed over the rollup equals the same sum over raw.
  SELECT sum(exact_hit_count) eh, sum(exact_miss_count) em, sum(semantic_hit_count) sh,
         sum(exact_saved_cost_usd) ec, sum(exact_saved_tokens) et, sum(prompt_cache_read_tokens) pt
    INTO r FROM aiqg.event_metrics_cache_1h WHERE tenant_id = 't11a';
  SELECT count(*) FILTER (WHERE cache_state = 'hit') eh, count(*) FILTER (WHERE cache_state = 'miss') em,
         count(*) FILTER (WHERE cache_state = 'semantic_hit') sh,
         sum(cache_saved_cost_usd) FILTER (WHERE cache_state = 'hit') ec,
         sum(COALESCE(cache_saved_prompt_tokens,0) + COALESCE(cache_saved_completion_tokens,0)) FILTER (WHERE cache_state = 'hit') et,
         sum(cache_read_tokens) pt
    INTO raw FROM aiqg.event_metrics WHERE tenant_id = 't11a';
  IF r.eh <> raw.eh OR r.em <> raw.em OR r.sh <> raw.sh OR abs(r.ec - raw.ec) > 1e-9 OR r.et <> raw.et OR r.pt <> raw.pt THEN
    RAISE EXCEPTION 'rollup % vs raw %', r, raw; END IF;
  IF to_regclass('aiqg.backfill_status') IS NULL THEN RAISE EXCEPTION 'aiqg.backfill_status missing'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'aiqg' AND indexname = 'event_metrics_semantic_hit_idx') THEN
    RAISE EXCEPTION 'semantic-hit index missing'; END IF;
  RAISE NOTICE '011 cache_1h: all checks passed';
END $$;
