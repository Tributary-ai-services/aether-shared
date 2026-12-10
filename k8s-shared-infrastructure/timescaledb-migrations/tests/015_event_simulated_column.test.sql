-- Run against a scratch database after 001..004, tas-spark-jobs/migrations/*.sql,
-- then 005..015 (it runs backfill/015_simulated_backfill.sql, which records a
-- marker in aiqg.backfill_status, so never against a real one):
--   psql -v ON_ERROR_STOP=1 -f 015_event_simulated_column.test.sql
-- Fails (RAISE EXCEPTION) on any mismatch.
\set ON_ERROR_STOP 1

-- t15a: one row of every shape the definition must classify.
--   k15-1 stamped JSON true                       -> simulated
--   k15-2 stamped string "true"                   -> simulated (->> reads 'true')
--   k15-3 stamped false                           -> real
--   k15-4 no stamp                                -> real
--   k15-5 demo scheduler, no stamp                -> real (deliberately)
--   k15-6 synthetic probe, no simulated stamp     -> real: synthetic is not simulated
--   k15-7 stamped true, already true in the column (a new writer's row)
INSERT INTO aiqg.event_metrics (time, tenant_id, response_event_id, status, source_app, raw)
VALUES
 ('2026-11-03 10:05+00', 't15a', 'k15-1', 'success', 'ev-motors-app',  '{"data":{"simulated":true}}'),
 ('2026-11-03 11:05+00', 't15a', 'k15-2', 'success', 'ev-motors-app',  '{"data":{"simulated":"true"}}'),
 ('2026-11-04 10:05+00', 't15a', 'k15-3', 'success', 'ev-motors-app',  '{"data":{"simulated":false}}'),
 ('2026-11-04 10:06+00', 't15a', 'k15-4', 'success', 'cs-agent-assist', '{"data":{}}'),
 ('2026-11-04 10:07+00', 't15a', 'k15-5', 'success', 'demo-scheduler', '{"data":{"source_app":"demo-scheduler"}}'),
 ('2026-11-04 10:08+00', 't15a', 'k15-6', 'success', 'claude code',    '{"data":{"synthetic":true}}');
INSERT INTO aiqg.event_metrics (time, tenant_id, response_event_id, status, raw, simulated)
VALUES ('2026-11-04 10:09+00', 't15a', 'k15-7', 'success', '{"data":{"simulated":true}}', true);

-- Tool calls: a simulation token of t15a, the same token under another
-- tenant (not that tenant's token, so real), and an unrelated token.
INSERT INTO aiqg.tool_call_events (occurred_at, tenant_id, event_id, token_id, tool_name, observed_by, outcome)
VALUES
 ('2026-11-03 10:05+00', 't15a', 'c15-1', '11111111-1111-5111-8111-111111111111', 'lookup', 'gateway', 'ok'),
 ('2026-11-03 10:06+00', 't15b', 'c15-2', '11111111-1111-5111-8111-111111111111', 'lookup', 'gateway', 'ok'),
 ('2026-11-03 10:07+00', 't15a', 'c15-3', '22222222-2222-4222-8222-222222222222', 'lookup', 'proxy',   'ok');

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM aiqg.event_metrics WHERE tenant_id = 't15a' AND simulated AND response_event_id <> 'k15-7') THEN
    RAISE EXCEPTION 'default: a row other than k15-7 reads simulated before the backfill';
  END IF;
  IF (SELECT attnotnull FROM pg_attribute WHERE attrelid = 'aiqg.event_metrics'::regclass AND attname = 'simulated') IS NOT TRUE
     OR (SELECT attnotnull FROM pg_attribute WHERE attrelid = 'aiqg.tool_call_events'::regclass AND attname = 'simulated') IS NOT TRUE THEN
    RAISE EXCEPTION 'simulated must be NOT NULL on both tables';
  END IF;
END $$;

\set sim_tokens '{t15a|11111111-1111-5111-8111-111111111111}'
\ir ../backfill/015_simulated_backfill.sql

DO $$
DECLARE got text; want text := 'k15-1,k15-2,k15-7';
BEGIN
  SELECT string_agg(response_event_id, ',' ORDER BY response_event_id) INTO got
    FROM aiqg.event_metrics WHERE tenant_id = 't15a' AND simulated;
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION 'event_metrics simulated rows: got %, want %', got, want;
  END IF;
  SELECT string_agg(event_id, ',' ORDER BY event_id) INTO got
    FROM aiqg.tool_call_events WHERE tenant_id IN ('t15a', 't15b') AND simulated;
  IF got IS DISTINCT FROM 'c15-1' THEN
    RAISE EXCEPTION 'tool_call_events simulated rows: got %, want c15-1', got;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM aiqg.backfill_status WHERE name = 'event_metrics_simulated_column') THEN
    RAISE EXCEPTION 'backfill marker not recorded';
  END IF;
  -- The column equals the read-time predicate on every row, both spellings.
  IF EXISTS (SELECT 1 FROM aiqg.event_metrics WHERE tenant_id = 't15a'
              AND (simulated IS DISTINCT FROM (COALESCE(raw->'data'->>'simulated', '') = 'true')
                   OR simulated IS DISTINCT FROM COALESCE((raw->'data'->>'simulated')::boolean, false))) THEN
    RAISE EXCEPTION 'column and read-time predicate disagree';
  END IF;
END $$;

\echo 015 backfill: re-run must change nothing
\ir ../backfill/015_simulated_backfill.sql

DO $$
BEGIN
  IF (SELECT count(*) FROM aiqg.event_metrics WHERE tenant_id = 't15a' AND simulated) <> 3 THEN
    RAISE EXCEPTION 're-run changed the simulated rows';
  END IF;
END $$;

\echo 015 OK
