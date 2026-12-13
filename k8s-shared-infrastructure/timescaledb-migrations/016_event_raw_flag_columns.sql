-- AIQG: the raw.data fields the Model selection Lab reads on every row,
-- promoted to columns on aiqg.event_metrics, so BE-2 (live cells) and the
-- Phase C locale column stop detoasting `raw`.
--
-- WHY. raw is pglz-compressed inline (~1.6 KB stored, 2.1 KB as text), and
-- touching it at all costs ~40 us a row on production: 5.9 s for EV Motors'
-- 137k events in 7 days, measured 2026-12-11 with `jsonb_typeof(raw)` alone.
-- That is the whole of what is left of both reads after the sort fence
-- (aiqg-dashboard-be #397). The same reads with these as columns take ~0.8 s.
--
-- THE DEFINITIONS. Each is exactly the expression the dashboard evaluates
-- at read time today (aiqg-dashboard-be internal/store/model_selection.go
-- cellsSQL / localeCellsSQL), with d = raw->'data':
--
--   synthetic         = COALESCE(d->>'synthetic', '') = 'true'
--   tools_declared    = COALESCE(d->>'tools_declared', '') = 'true'
--   schema_requested  = COALESCE(d->>'schema_requested', '') = 'true'
--     The readers spell these COALESCE((d->>'x')::boolean, false). The two
--     agree on every value the gateway and simulator write (JSON true/false
--     or absent: every present value on production was a JSON boolean,
--     checked 2026-12-11 over all 163,638 rows), and the `= 'true'` form can
--     never fail a writer's batch on a malformed value. The backfill checks
--     both spellings on every row before recording its marker, as 015 did.
--     synthetic is our own probes' stamp; it is NOT the source-app denylist,
--     which readers keep applying to the source_app column.
--
--   locale            = NULLIF(BTRIM(COALESCE(NULLIF(d->>'target_locale', ''),
--                                             NULLIF(d->'labels'->>'target_locale', ''),
--                                             d->'labels'->>'locale')), '')
--     The locale the request was for: the built-in field (the simulator's),
--     then TAS-Labels target_locale, then labels.locale. NULL when none is
--     set or it is blank. As sent: not lower-cased, '_' not rewritten; the
--     tier lookup does that at read time against the caller's table.
--
--   locale_tier       = d->>'locale_tier'
--   pack              = d->>'pack'
--     Verbatim. Only the simulator writes them, and readers trust them on
--     simulated rows only (the `simulated` column, 015), so they are stored
--     on every row as sent and the read decides.
--
-- WHY NOT NULL DEFAULT false for the flags, NULL for the text. As with 015:
-- a constant default is metadata-only (atthasmissing), and event_metrics has
-- no compression (checked 2026-12-10), so the ALTER rewrites no chunk. NULL
-- is the correct value for an absent text field, so the text columns need no
-- default.
--
-- UNTIL THE BACKFILL RUNS every pre-existing row reads false / NULL. That is
-- why no reader may use these before backfill/016_raw_flag_backfill.sql has
-- recorded event_metrics_raw_flag_columns in aiqg.backfill_status; the
-- dashboard checks the marker at read time and keeps reading raw until then.
-- The rollout order is in that file's header.
--
-- tas-spark-jobs migrations/006_raw_flag_columns.sql repeats this ALTER
-- verbatim, because its aggregator writes the columns and that file may be
-- applied before this Job runs. Whichever runs first creates them.
--
-- The migrate Job re-runs every file; lock_timeout keeps a re-run from
-- holding up the Spark inserts that would queue behind it.
SET lock_timeout = '10s';

ALTER TABLE aiqg.event_metrics
  ADD COLUMN IF NOT EXISTS synthetic        BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS tools_declared   BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS schema_requested BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS locale           TEXT,
  ADD COLUMN IF NOT EXISTS locale_tier      TEXT,
  ADD COLUMN IF NOT EXISTS pack             TEXT;

RESET lock_timeout;
