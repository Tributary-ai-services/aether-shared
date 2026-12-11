-- Run against a scratch database after 001..004, tas-spark-jobs/migrations/*.sql,
-- then 005..016 (it runs backfill/016_raw_flag_backfill.sql, which records a
-- marker in aiqg.backfill_status, so never against a real one):
--   psql -v ON_ERROR_STOP=1 -f 016_event_raw_flag_columns.test.sql
-- Fails (RAISE EXCEPTION) on any mismatch.
\set ON_ERROR_STOP 1

-- The backfill verifies the WHOLE table, source_app included. 015's fixture
-- sets source_app columns its raw does not carry (it tests another column),
-- so a scratch database that ran 015's test first would fail here for a
-- reason that is not 016's. Remove it.
DELETE FROM aiqg.event_metrics WHERE tenant_id = 't15a';

-- t16a: one row of every shape the definitions must classify.
--   k16-1 every flag true, built-in locale with blanks around it
--   k16-2 flags false, labels.target_locale (built-in empty string)
--   k16-3 flags absent, labels.locale only
--   k16-4 flags as the string "true"; blank labels.locale -> no locale
--   k16-5 no data at all
--   k16-6 simulated, pack and tier stamped
--   k16-7 already written by a new writer (columns set; backfill keeps them)
INSERT INTO aiqg.event_metrics (time, tenant_id, response_event_id, status, raw)
VALUES
 ('2026-11-03 10:05+00', 't16a', 'k16-1', 'success', '{"data":{"synthetic":true,"tools_declared":true,"schema_requested":true,"target_locale":" fr_CA "}}'),
 ('2026-11-03 11:05+00', 't16a', 'k16-2', 'success', '{"data":{"synthetic":false,"tools_declared":false,"schema_requested":false,"target_locale":"","labels":{"target_locale":"es-US","locale":"xx"}}}'),
 ('2026-11-04 10:05+00', 't16a', 'k16-3', 'success', '{"data":{"labels":{"locale":"ko-US"}}}'),
 ('2026-11-04 10:06+00', 't16a', 'k16-4', 'success', '{"data":{"tools_declared":"true","labels":{"locale":"   "}}}'),
 ('2026-11-04 10:07+00', 't16a', 'k16-5', 'success', '{}'),
 ('2026-11-04 10:08+00', 't16a', 'k16-6', 'success', '{"data":{"simulated":true,"pack":"ev-localization@3","locale_tier":"mid","target_locale":"zh-Hans"}}');
INSERT INTO aiqg.event_metrics (time, tenant_id, response_event_id, status, raw, synthetic, tools_declared, schema_requested, locale, locale_tier, pack)
VALUES ('2026-11-04 10:09+00', 't16a', 'k16-7', 'success', '{"data":{"tools_declared":true,"pack":"p@1","labels":{"locale":"de-DE"}}}',
        false, true, false, 'de-DE', NULL, 'p@1');

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM aiqg.event_metrics WHERE tenant_id = 't16a' AND response_event_id <> 'k16-7'
              AND (synthetic OR tools_declared OR schema_requested OR locale IS NOT NULL OR locale_tier IS NOT NULL OR pack IS NOT NULL)) THEN
    RAISE EXCEPTION 'default: a pre-backfill row reads a value';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'aiqg.event_metrics'::regclass
              AND attname IN ('synthetic', 'tools_declared', 'schema_requested') AND NOT attnotnull) THEN
    RAISE EXCEPTION 'the three flags must be NOT NULL';
  END IF;
END $$;

\ir ../backfill/016_raw_flag_backfill.sql

DO $$
DECLARE got text;
  want text := 'k16-1:t,t,t,fr_CA,,|k16-2:f,f,f,es-US,,|k16-3:f,f,f,ko-US,,|k16-4:f,t,f,,,|k16-5:f,f,f,,,|k16-6:f,f,f,zh-Hans,mid,ev-localization@3|k16-7:f,t,f,de-DE,,p@1';
BEGIN
  SELECT string_agg(format('%s:%s,%s,%s,%s,%s,%s', response_event_id,
           CASE WHEN synthetic THEN 't' ELSE 'f' END, CASE WHEN tools_declared THEN 't' ELSE 'f' END,
           CASE WHEN schema_requested THEN 't' ELSE 'f' END,
           COALESCE(locale, ''), COALESCE(locale_tier, ''), COALESCE(pack, '')), '|' ORDER BY response_event_id)
    INTO got FROM aiqg.event_metrics WHERE tenant_id = 't16a';
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION E'016 columns:\n got %\nwant %', got, want;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM aiqg.backfill_status WHERE name = 'event_metrics_raw_flag_columns') THEN
    RAISE EXCEPTION 'backfill marker not recorded';
  END IF;
END $$;

\echo 016 backfill: re-run must change nothing
CREATE TEMP TABLE t016_before AS SELECT rows_updated FROM aiqg.backfill_status WHERE name = 'event_metrics_raw_flag_columns';
\ir ../backfill/016_raw_flag_backfill.sql
DO $$
BEGIN
  IF (SELECT rows_updated FROM aiqg.backfill_status WHERE name = 'event_metrics_raw_flag_columns') <> (SELECT rows_updated FROM t016_before) THEN
    RAISE EXCEPTION 're-run updated rows';
  END IF;
END $$;

\echo 016 backfill: a row an old writer left unfilled is repaired by a re-run
DELETE FROM aiqg.backfill_status WHERE name = 'event_metrics_raw_flag_columns';
UPDATE aiqg.event_metrics SET tools_declared = false WHERE tenant_id = 't16a' AND response_event_id = 'k16-1';
DO $$
DECLARE n bigint;
BEGIN
  SELECT count(*) INTO n FROM aiqg.event_metrics e CROSS JOIN LATERAL (SELECT e.raw->'data' AS d OFFSET 0) x
   WHERE e.tenant_id = 't16a' AND e.tools_declared IS DISTINCT FROM COALESCE((x.d->>'tools_declared')::boolean, false);
  IF n <> 1 THEN
    RAISE EXCEPTION 'verify predicate should see exactly the one stale row, saw %', n;
  END IF;
END $$;
\ir ../backfill/016_raw_flag_backfill.sql
DO $$
BEGIN
  IF (SELECT tools_declared FROM aiqg.event_metrics WHERE tenant_id = 't16a' AND response_event_id = 'k16-1') IS NOT TRUE THEN
    RAISE EXCEPTION 'the backfill did not repair a stale row';
  END IF;
END $$;

DELETE FROM aiqg.event_metrics WHERE tenant_id = 't16a';
\echo 016 OK
