-- Run against a scratch database after 001..004, tas-spark-jobs/migrations/*.sql,
-- then 005..013:
--   psql -v ON_ERROR_STOP=1 -f 013_event_metrics_clear_1h.test.sql
-- Fails (RAISE EXCEPTION) on any mismatch. Also checks 012's index exists
-- and serves the tagged-rows predicate.
\set ON_ERROR_STOP 1
-- t13a/qa/anthropic, one hour: minute :05 has three scored misses, minute :20
-- has two cache hits (composite but no efficacy, cost or reliability) and
-- minute :30 one blocked request with no scores. t13b: a NULL workflow, so
-- the NULL key must join.
INSERT INTO aiqg.event_metrics (time, tenant_id, workflow, vendor, model, status,
                                clear_composite, clear_cost, clear_latency, clear_efficacy, clear_assurance, clear_reliability,
                                response_event_id, tags)
VALUES
 ('2026-11-02 10:05:01+00', 't13a', 'qa', 'anthropic', 'm', 'success', 84, 70, 90, 90, 100, 100, 'c13-1', NULL),
 ('2026-11-02 10:05:02+00', 't13a', 'qa', 'anthropic', 'm', 'success', 76, 70, 90, 60, 100,  75, 'c13-2', '{"pii-email": 1}'),
 ('2026-11-02 10:05:03+00', 't13a', 'qa', 'anthropic', 'm', 'success', 84, 70, 90, 90, 100, 100, 'c13-3', NULL),
 ('2026-11-02 10:20:01+00', 't13a', 'qa', 'anthropic', 'm', 'success', 97, NULL, 95, NULL, 100, NULL, 'c13-4', NULL),
 ('2026-11-02 10:20:02+00', 't13a', 'qa', 'anthropic', 'm', 'success', 97, NULL, 95, NULL, 100, NULL, 'c13-5', NULL),
 ('2026-11-02 10:30:00+00', 't13a', 'qa', 'anthropic', 'm', 'blocked', NULL, NULL, NULL, NULL, NULL, NULL, 'c13-6', NULL),
 ('2026-11-02 10:40:00+00', 't13b', NULL, 'openai', 'm', 'success', 80, 80, 80, 80, 80, 80, 'c13-7', NULL);
CALL refresh_continuous_aggregate('aiqg.event_metrics_1m', '2026-11-02 10:00', '2026-11-02 11:00');
CALL refresh_continuous_aggregate('aiqg.event_metrics_1h', '2026-11-02 10:00', '2026-11-02 11:00');
CALL refresh_continuous_aggregate('aiqg.event_metrics_clear_1h', '2026-11-02 10:00', '2026-11-02 11:00');
DO $$
DECLARE r record; n int; unmatched int;
BEGIN
  SELECT count(*) INTO n FROM aiqg.event_metrics_clear_1h WHERE tenant_id IN ('t13a', 't13b');
  IF n <> 2 THEN RAISE EXCEPTION 'clear_1h rows = %, want 2', n; END IF;
  -- One row per event_metrics_1h row, NULL keys included, request counts agreeing.
  SELECT count(*) FILTER (WHERE n.bucket IS NULL OR n.request_count <> h.request_count) INTO unmatched
    FROM aiqg.event_metrics_1h h
    LEFT JOIN aiqg.event_metrics_clear_1h n
      ON n.tenant_id = h.tenant_id AND n.bucket = h.bucket
     AND n.workflow IS NOT DISTINCT FROM h.workflow AND n.vendor IS NOT DISTINCT FROM h.vendor
   WHERE h.tenant_id IN ('t13a', 't13b');
  IF unmatched <> 0 THEN RAISE EXCEPTION '% event_metrics_1h rows without a matching clear_1h row', unmatched; END IF;
  SELECT * INTO r FROM aiqg.event_metrics_clear_1h WHERE tenant_id = 't13a';
  IF r.request_count <> 6 OR r.clear_composite_n <> 5 OR r.clear_efficacy_n <> 3 OR r.clear_cost_n <> 3
     OR r.clear_latency_n <> 5 OR r.clear_assurance_n <> 5 OR r.clear_reliability_n <> 3
     OR r.clear_efficacy_sum <> 240 OR r.clear_composite_sum <> 438 THEN
    RAISE EXCEPTION 't13a sums/counts wrong: %', r; END IF;
  -- The point of 013: efficacy = sum / count is the raw mean (80); the 1h
  -- rollup's request-weighted value is 240/6 = 40, because the hit minute
  -- and the blocked minute count in its denominator.
  SELECT n.clear_efficacy_sum::numeric / n.clear_efficacy_n AS fixed, h.avg_efficacy AS old INTO r
    FROM aiqg.event_metrics_1h h JOIN aiqg.event_metrics_clear_1h n USING (bucket, tenant_id)
   WHERE h.tenant_id = 't13a';
  IF r.fixed <> (SELECT avg(clear_efficacy) FROM aiqg.event_metrics WHERE tenant_id = 't13a') OR r.old <> 40 THEN
    RAISE EXCEPTION 'efficacy fixed %, old %', r.fixed, r.old; END IF;
  RAISE NOTICE '013 clear_1h: all checks passed';
END $$;
-- 012: the partial index exists on the hypertable and matches the predicate.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'aiqg' AND tablename = 'event_metrics'
                   AND indexname = 'event_metrics_tagged_idx' AND indexdef LIKE '%WHERE (tags IS NOT NULL)%') THEN
    RAISE EXCEPTION '012 event_metrics_tagged_idx missing'; END IF;
  RAISE NOTICE '012 event_metrics_tagged_idx: present';
END $$;
