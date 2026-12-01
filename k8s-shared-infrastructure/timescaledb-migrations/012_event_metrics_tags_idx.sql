-- AIQG-120: a partial index for the few events that carry findings tags.
--
-- aiqg-dashboard-be's timescale.Findings (Home's Data safety and needs
-- attention, /metrics/data-safety) expands `tags` with jsonb_each for one
-- tenant over the month so far. Almost no row has tags: measured 2026-11-30
-- on EV Motors (d3ea7d6d-...), 3,522 of 137,445 rows since 2026-11-01, the
-- other 133,923 NULL. The reader ran jsonb_each on every one of them and
-- took 1.65-2.2 s, most of it JIT compilation the planner chose because the
-- row estimate was the whole tenant-month.
--
-- aiqg-dashboard-be 0.51.0 adds `tags IS NOT NULL` to that WHERE, which
-- returns the identical rows (jsonb_each of a NULL yields nothing; checked
-- live, 1,782 rows both ways, EXCEPT empty in both directions). With the
-- predicate alone it drops to ~0.4 s, still sequentially scanning the newest
-- chunks for the tenant. This index matches the predicate exactly, so the
-- read becomes an index scan over the tagged rows only. On a copy of the
-- live hypertable (158,714 rows) the plan switched from a parallel seq scan
-- of the two newest chunks to an index scan of this index on every chunk,
-- execution 35 ms -> 18 ms.
--
-- event_metrics is not compressed, so a plain CREATE INDEX covers every
-- chunk. It takes a SHARE lock on each chunk while it builds (writes wait,
-- reads do not); at ~160k rows that is a few seconds. IF NOT EXISTS makes
-- the re-run the migrate Job does every time a no-op.

CREATE INDEX IF NOT EXISTS event_metrics_tagged_idx
    ON aiqg.event_metrics (tenant_id, "time" DESC)
    WHERE tags IS NOT NULL;
