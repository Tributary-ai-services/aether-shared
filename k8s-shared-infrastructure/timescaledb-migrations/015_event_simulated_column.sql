-- AIQG: a first-class `simulated` column on the two raw event hypertables,
-- so a reader that separates real traffic from Simulate volume's modelled
-- traffic stops detoasting `raw` (or joining the Postgres simulation-token
-- table) to do it.
--
-- THE DEFINITION. One per table, each exactly the predicate the dashboard
-- used at read time before this column existed, so no figure moves when a
-- reader switches to the column:
--
--   aiqg.event_metrics.simulated
--       = raw->'data'->>'simulated' = 'true'
--     The stamp Simulate volume (aiqg-dashboard-be internal/simulate) writes
--     on every event it inserts. The gateway never sets the field. As
--     measured 2026-12-10 it is either a JSON boolean `true` or absent, so
--     the two spellings the readers used (`(...)::boolean` and `= 'true'`)
--     agree on every stored row.
--
--   aiqg.tool_call_events.simulated
--       = token_id is one of the tenant's aiqg.simulation_token rows
--     The simulator writes tool calls with no other mark (Plan #23 B3,
--     aiqg-dashboard-be internal/orgtools). The token table lives in the
--     Postgres `aiqg` database, so before this column the weekly tool series
--     looked the tokens up there and passed them in on every read.
--
--   Synthetic traffic (our own probes: raw.data.synthetic and the
--   go-aiqg-resilience source-app denylist) is a different thing and is NOT
--   folded in. Neither is the EV Motors demo scheduler
--   (source_app = 'demo-scheduler'): it is real gateway traffic and stays
--   simulated = false.
--
-- WHY NOT NULL DEFAULT false. Every writer that exists sets it or relies on
-- the default being right (tas-spark-jobs maps the stamp from raw; the
-- simulator writes true; gateway traffic is never simulated), so NULL would
-- only ever mean "written before this column", which the backfill erases. A
-- constant default is metadata-only in PostgreSQL 11+ (pg_attribute
-- atthasmissing), so on these uncompressed hypertables (compression is not
-- enabled on either, checked 2026-12-10) the ALTER rewrites no chunk.
-- Measured on a copy of production (162k events, 48k tool calls): see the PR.
--
-- UNTIL THE BACKFILL RUNS every pre-existing simulated row reads false. That
-- is why no reader may use the column before
-- backfill/015_simulated_backfill.sql has recorded its marker in
-- aiqg.backfill_status (event_metrics_simulated_column). The rollout order is
-- in that file's header.
--
-- tas-spark-jobs migrations/005_simulated_column.sql repeats the
-- event_metrics ALTER verbatim, because its aggregator writes the column and
-- that file may be applied before this Job runs. Whichever runs first creates
-- it; the other is a no-op.
--
-- The migrate Job re-runs every file. ALTER TABLE takes its lock before it
-- checks IF NOT EXISTS, so a re-run still queues briefly behind an open
-- Spark insert; lock_timeout keeps it from holding up the inserts that queue
-- behind it in turn.
SET lock_timeout = '10s';

ALTER TABLE aiqg.event_metrics
  ADD COLUMN IF NOT EXISTS simulated BOOLEAN NOT NULL DEFAULT false;

ALTER TABLE aiqg.tool_call_events
  ADD COLUMN IF NOT EXISTS simulated BOOLEAN NOT NULL DEFAULT false;

RESET lock_timeout;
