-- Read-only check for 016: per tenant, the rows on which each promoted
-- column differs from its read-time definition, over the whole retained
-- window. Every mismatch count must be 0. Safe to run any time (it detoasts
-- raw once per event row).
--
--   kubectl -n tas-shared exec -i timescaledb-shared-0 -- \
--     sh -c 'psql -U "$POSTGRES_USER" -d tas_events' < 016_raw_flag_verify.sql

SELECT e.tenant_id,
       count(*) AS events,
       count(*) FILTER (WHERE e.synthetic)        AS synthetic,
       count(*) FILTER (WHERE e.tools_declared)   AS tools_declared,
       count(*) FILTER (WHERE e.schema_requested) AS schema_requested,
       count(e.locale)                            AS with_locale,
       count(*) FILTER (WHERE e.synthetic IS DISTINCT FROM COALESCE((x.d->>'synthetic')::boolean, false))               AS synthetic_mismatched,
       count(*) FILTER (WHERE e.tools_declared IS DISTINCT FROM COALESCE((x.d->>'tools_declared')::boolean, false))     AS tools_mismatched,
       count(*) FILTER (WHERE e.schema_requested IS DISTINCT FROM COALESCE((x.d->>'schema_requested')::boolean, false)) AS schema_mismatched,
       count(*) FILTER (WHERE e.locale IS DISTINCT FROM NULLIF(BTRIM(COALESCE(NULLIF(x.d->>'target_locale', ''),
                                  NULLIF(x.d->'labels'->>'target_locale', ''), x.d->'labels'->>'locale')), ''))     AS locale_mismatched,
       count(*) FILTER (WHERE e.locale_tier IS DISTINCT FROM x.d->>'locale_tier')                                       AS tier_mismatched,
       count(*) FILTER (WHERE e.pack IS DISTINCT FROM x.d->>'pack')                                                     AS pack_mismatched,
       count(*) FILTER (WHERE COALESCE(e.source_app, '') IS DISTINCT FROM COALESCE(x.d->>'source_app', ''))            AS source_app_mismatched
  FROM aiqg.event_metrics e
  CROSS JOIN LATERAL (SELECT e.raw->'data' AS d OFFSET 0) x
 GROUP BY 1
 ORDER BY 1;

SELECT * FROM aiqg.backfill_status WHERE name = 'event_metrics_raw_flag_columns';
