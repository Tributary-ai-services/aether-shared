-- Run against a scratch database after 001..004, tas-spark-jobs/migrations/*.sql,
-- then 005..010:
--   psql -v ON_ERROR_STOP=1 -f 010_event_metrics_actor_counts_1h.test.sql
-- Fails (RAISE EXCEPTION) on any mismatch.
\set ON_ERROR_STOP 1
-- t10a/kc-a: 3 scored misses and 2 cache hits in one hour (a hit has a
-- composite but no efficacy, cost or reliability), plus one blocked request
-- with no scores at all. t10b: an untokened group, so the NULL keys must join.
INSERT INTO aiqg.event_metrics (time, tenant_id, token_id, owner_sub, user_id, source_app, workflow, vendor, model, status,
                                clear_composite, clear_cost, clear_latency, clear_efficacy, clear_assurance, clear_reliability,
                                response_event_id)
VALUES
 ('2026-11-01 10:05+00', 't10a', '00000000-0000-0000-0000-000000000001', 'kc-a', 'u1', 'app', 'qa', 'anthropic', 'm', 'success', 84, 70, 90, 90, 100, 100, 'c10-1'),
 ('2026-11-01 10:10+00', 't10a', '00000000-0000-0000-0000-000000000001', 'kc-a', 'u1', 'app', 'qa', 'anthropic', 'm', 'success', 76, 70, 90, 60, 100,  75, 'c10-2'),
 ('2026-11-01 10:15+00', 't10a', '00000000-0000-0000-0000-000000000001', 'kc-a', 'u1', 'app', 'qa', 'anthropic', 'm', 'success', 84, 70, 90, 90, 100, 100, 'c10-3'),
 ('2026-11-01 10:20+00', 't10a', '00000000-0000-0000-0000-000000000001', 'kc-a', 'u1', 'app', 'qa', 'anthropic', 'm', 'success', 97, NULL, 95, NULL, 100, NULL, 'c10-4'),
 ('2026-11-01 10:25+00', 't10a', '00000000-0000-0000-0000-000000000001', 'kc-a', 'u1', 'app', 'qa', 'anthropic', 'm', 'success', 97, NULL, 95, NULL, 100, NULL, 'c10-5'),
 ('2026-11-01 10:30+00', 't10a', '00000000-0000-0000-0000-000000000001', 'kc-a', 'u1', 'app', 'qa', 'anthropic', 'm', 'blocked', NULL, NULL, NULL, NULL, NULL, NULL, 'c10-6'),
 ('2026-11-01 10:40+00', 't10b', NULL, NULL, NULL, NULL, 'qa', 'openai', 'm', 'success', 80, 80, 80, 80, 80, 80, 'c10-7');
CALL refresh_continuous_aggregate('aiqg.event_metrics_actor_1h', '2026-11-01', '2026-11-02');
CALL refresh_continuous_aggregate('aiqg.event_metrics_actor_counts_1h', '2026-11-01', '2026-11-02');
DO $$
DECLARE r record; n int; unmatched int;
BEGIN
  SELECT count(*) INTO n FROM aiqg.event_metrics_actor_counts_1h WHERE tenant_id IN ('t10a', 't10b') AND bucket >= '2026-11-01' AND bucket < '2026-11-02';
  IF n <> 2 THEN RAISE EXCEPTION 'counts rows = %, want 2', n; END IF;
  -- One counts row per actor_1h row, NULL keys included, request counts agreeing.
  SELECT count(*) FILTER (WHERE n.bucket IS NULL OR n.request_count <> a.request_count) INTO unmatched
    FROM aiqg.event_metrics_actor_1h a
    LEFT JOIN aiqg.event_metrics_actor_counts_1h n
      ON n.tenant_id = a.tenant_id AND n.bucket = a.bucket
     AND n.token_id IS NOT DISTINCT FROM a.token_id AND n.owner_sub IS NOT DISTINCT FROM a.owner_sub
     AND n.user_id IS NOT DISTINCT FROM a.user_id AND n.agent_id IS NOT DISTINCT FROM a.agent_id
     AND n.source_app IS NOT DISTINCT FROM a.source_app AND n.workflow IS NOT DISTINCT FROM a.workflow
     AND n.vendor IS NOT DISTINCT FROM a.vendor AND n.model IS NOT DISTINCT FROM a.model
   WHERE a.tenant_id IN ('t10a', 't10b') AND a.bucket >= '2026-11-01' AND a.bucket < '2026-11-02';
  IF unmatched <> 0 THEN RAISE EXCEPTION '% actor_1h rows without a matching counts row', unmatched; END IF;
  SELECT * INTO r FROM aiqg.event_metrics_actor_counts_1h WHERE tenant_id = 't10a';
  IF r.request_count <> 6 OR r.clear_composite_n <> 5 OR r.clear_efficacy_n <> 3 OR r.clear_cost_n <> 3
     OR r.clear_latency_n <> 5 OR r.clear_assurance_n <> 5 OR r.clear_reliability_n <> 3 THEN
    RAISE EXCEPTION 't10a counts wrong: %', r; END IF;
  -- The point of 010: Quality = efficacy sum / efficacy count equals the raw
  -- mean (80), where dividing by the composite count read 48.
  SELECT a.clear_efficacy_sum::numeric / n.clear_efficacy_n AS fixed, a.clear_efficacy_sum::numeric / a.clear_n AS old INTO r
    FROM aiqg.event_metrics_actor_1h a JOIN aiqg.event_metrics_actor_counts_1h n USING (bucket, tenant_id)
   WHERE a.tenant_id = 't10a';
  IF r.fixed <> (SELECT avg(clear_efficacy) FROM aiqg.event_metrics WHERE tenant_id = 't10a') OR r.old <> 48 THEN
    RAISE EXCEPTION 'quality fixed %, old %', r.fixed, r.old; END IF;
  RAISE NOTICE '010 actor_counts_1h: all checks passed';
END $$;
