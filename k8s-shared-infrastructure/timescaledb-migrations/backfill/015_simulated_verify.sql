-- Read-only check for 015: per tenant, the rows the simulated column marks
-- against the rows the read-time definition marks, over the whole retained
-- window. Every `mismatched` must be 0. Safe to run any time (it detoasts
-- raw once per event row: ~20 s on 162k rows, 2026-12-10).
--
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c 'psql -U "$POSTGRES_USER" -d tas_events' < 015_simulated_verify.sql
--
-- The tool-call half needs the simulation tokens from the Postgres `aiqg`
-- database, passed as in 015_simulated_backfill.sql (-v sim_tokens='{...}');
-- without them only the event half runs.
--
-- Expected on 2026-12-10 (from production's read-time predicate):
--   EV Motors d3ea7d6d-...: 136,710 simulated of 140,974 events; 46,922 of 47,962 tool calls
--   TAS       65ea3247-...: 0 of 1,707 events; 0 of 22 tool calls
--   demo      a689c0b2-...: 0 of 19,666 events; 0 of 3 tool calls
-- (later rows only add to these.)

SELECT tenant_id,
       count(*)                                                                       AS events,
       count(*) FILTER (WHERE simulated)                                              AS by_column,
       count(*) FILTER (WHERE COALESCE(raw->'data'->>'simulated', '') = 'true')       AS by_definition,
       count(*) FILTER (WHERE simulated IS DISTINCT FROM
                              (COALESCE(raw->'data'->>'simulated', '') = 'true'))     AS mismatched
  FROM aiqg.event_metrics
 GROUP BY 1
 ORDER BY 1;

\if :{?sim_tokens}
WITH tok AS (
  SELECT split_part(p, '|', 1) AS tenant_id, split_part(p, '|', 2)::uuid AS token_id
    FROM unnest(:'sim_tokens'::text[]) AS p WHERE p LIKE '%|%')
SELECT e.tenant_id,
       count(*)                                                        AS tool_calls,
       count(*) FILTER (WHERE e.simulated)                             AS by_column,
       count(*) FILTER (WHERE t.token_id IS NOT NULL)                  AS by_definition,
       count(*) FILTER (WHERE e.simulated IS DISTINCT FROM (t.token_id IS NOT NULL)) AS mismatched
  FROM aiqg.tool_call_events e
  LEFT JOIN tok t ON t.tenant_id = e.tenant_id AND t.token_id = e.token_id
 GROUP BY 1
 ORDER BY 1;
\endif
