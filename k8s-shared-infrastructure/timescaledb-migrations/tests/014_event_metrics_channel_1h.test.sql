-- Run against a scratch database after 001..004, tas-spark-jobs/migrations/*.sql,
-- then 005..014:
--   psql -v ON_ERROR_STOP=1 -f 014_event_metrics_channel_1h.test.sql
-- Fails (RAISE EXCEPTION) on any mismatch.
\set ON_ERROR_STOP 1
-- t14a, one hour: three simulated 'vehicle' requests (one an error, one a
-- cache hit with no efficacy), one live request labelled 'web' through
-- raw.data.labels, one whose simulated channel is '' but whose label says
-- 'web' (the label wins over an empty field), and one untagged request that
-- must not appear at all.
INSERT INTO aiqg.event_metrics (time, tenant_id, status, clear_efficacy, end_to_end_ms,
                                total_cost_usd, cache_aware_total_cost_usd, response_event_id, raw)
VALUES
 ('2026-11-02 10:05:00+00', 't14a', 'success', 90,   400, 0.10, NULL, 'h14-1', '{"data":{"channel":"vehicle","simulated":true}}'),
 ('2026-11-02 10:06:00+00', 't14a', 'error',   60,  4000, 0.20, 0.05, 'h14-2', '{"data":{"channel":"vehicle","simulated":true}}'),
 ('2026-11-02 10:07:00+00', 't14a', 'success', NULL, 100, 0.00, NULL, 'h14-3', '{"data":{"channel":"vehicle","simulated":true}}'),
 ('2026-11-02 10:08:00+00', 't14a', 'success', 80, 70000, 0.30, NULL, 'h14-4', '{"data":{"labels":{"channel":"web"}}}'),
 ('2026-11-02 10:09:00+00', 't14a', 'success', 70,  1500, 0.40, NULL, 'h14-5', '{"data":{"channel":"","labels":{"channel":"web"}}}'),
 ('2026-11-02 10:10:00+00', 't14a', 'success', 50,   300, 9.99, NULL, 'h14-6', '{"data":{}}');
CALL refresh_continuous_aggregate('aiqg.event_metrics_channel_1h', '2026-11-02 10:00', '2026-11-02 11:00');
DO $$
DECLARE r record; n int;
BEGIN
  SELECT count(*) INTO n FROM aiqg.event_metrics_channel_1h WHERE tenant_id = 't14a';
  IF n <> 2 THEN RAISE EXCEPTION 'channel_1h rows = %, want 2 (vehicle, web; the untagged row excluded)', n; END IF;
  SELECT * INTO r FROM aiqg.event_metrics_channel_1h WHERE tenant_id = 't14a' AND channel = 'vehicle';
  IF r.request_count <> 3 OR r.error_count <> 1 OR abs(r.cost_usd - 0.15) > 1e-9
     OR r.clear_efficacy_sum <> 150 OR r.clear_efficacy_n <> 2 OR r.latency_n <> 3
     OR r.lat_le_250 <> 1 OR r.lat_le_500 <> 2 OR r.lat_le_3000 <> 2 OR r.lat_le_5000 <> 3 OR r.lat_le_300000 <> 3 THEN
    RAISE EXCEPTION 'vehicle row wrong: %', r; END IF;
  SELECT * INTO r FROM aiqg.event_metrics_channel_1h WHERE tenant_id = 't14a' AND channel = 'web';
  IF r.request_count <> 2 OR r.error_count <> 0 OR abs(r.cost_usd - 0.70) > 1e-9
     OR r.clear_efficacy_sum <> 150 OR r.clear_efficacy_n <> 2
     OR r.lat_le_2000 <> 1 OR r.lat_le_60000 <> 1 OR r.lat_le_90000 <> 2 THEN
    RAISE EXCEPTION 'web row wrong: %', r; END IF;
  RAISE NOTICE '014 channel_1h: all checks passed';
END $$;
