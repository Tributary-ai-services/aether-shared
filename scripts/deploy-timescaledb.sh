#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../k8s-shared-infrastructure"
MIGRATIONS_DIR="$INFRA_DIR/timescaledb-migrations"
NAMESPACE="tas-shared"

echo "=== Deploying TimescaleDB for TAS Events Pipeline ==="

# 1. Apply StatefulSet + Service + Secret
echo "Applying TimescaleDB StatefulSet..."
kubectl apply -f "$INFRA_DIR/timescaledb.yaml"

# 2. Wait for TimescaleDB to be ready
echo "Waiting for TimescaleDB pod to be ready..."
kubectl wait --for=condition=ready pod -l app=timescaledb-shared -n "$NAMESPACE" --timeout=120s

# 3. Create ConfigMap from SQL migration files
echo "Creating migrations ConfigMap..."
kubectl create configmap timescaledb-migrations \
  -n "$NAMESPACE" \
  --from-file="$MIGRATIONS_DIR/001_events.sql" \
  --from-file="$MIGRATIONS_DIR/002_aggregates.sql" \
  --from-file="$MIGRATIONS_DIR/003_retention.sql" \
  --from-file="$MIGRATIONS_DIR/004_aiqg_event_metrics.sql" \
  --from-file="$MIGRATIONS_DIR/005_aiqg_mcp_read_layer.sql" \
  --from-file="$MIGRATIONS_DIR/006_aiqg_event_metrics_retention.sql" \
  --from-file="$MIGRATIONS_DIR/007_event_metrics_token_owner.sql" \
  --from-file="$MIGRATIONS_DIR/008_event_metrics_actor_1h.sql" \
  --from-file="$MIGRATIONS_DIR/009_tool_call.sql" \
  --from-file="$MIGRATIONS_DIR/010_event_metrics_actor_counts_1h.sql" \
  --from-file="$MIGRATIONS_DIR/011_event_metrics_cache_1h.sql" \
  --from-file="$MIGRATIONS_DIR/012_event_metrics_tags_idx.sql" \
  --from-file="$MIGRATIONS_DIR/013_event_metrics_clear_1h.sql" \
  --from-file="$MIGRATIONS_DIR/014_event_metrics_channel_1h.sql" \
  --from-file="$MIGRATIONS_DIR/015_event_simulated_column.sql" \
  --from-file="$MIGRATIONS_DIR/016_event_raw_flag_columns.sql" \
  --dry-run=client -o yaml | kubectl apply -f -

# 4. Delete previous migration job if it exists (jobs are immutable)
kubectl delete job timescaledb-migrate -n "$NAMESPACE" --ignore-not-found

# 5. Run migration job
echo "Running migrations..."
kubectl apply -f "$INFRA_DIR/timescaledb-migrations-job.yaml"

# 6. Wait for migration to complete
echo "Waiting for migrations to finish..."
kubectl wait --for=condition=complete job/timescaledb-migrate -n "$NAMESPACE" --timeout=120s

echo "=== TimescaleDB deployment complete ==="
echo ""
echo "One-time backfills are NOT run by the Job (it re-runs every file). After the"
echo "first apply of 010/011/013, run them by hand, in order, per their headers:"
echo "  $MIGRATIONS_DIR/backfill/010_actor_counts_backfill.sql"
echo "  $MIGRATIONS_DIR/backfill/011_cache_columns_backfill.sql   (after tas-spark-jobs 0.6.0 and aiqg-dashboard-be 0.50.0 are deployed)"
echo "  $MIGRATIONS_DIR/backfill/013_clear_1h_backfill.sql"
echo "  $MIGRATIONS_DIR/backfill/015_simulated_backfill.sql      (after tas-spark-jobs 0.7.0 and aiqg-dashboard-be 0.72.0 are deployed; needs -v sim_tokens, see its header)"
echo "  $MIGRATIONS_DIR/backfill/016_raw_flag_backfill.sql       (after tas-spark-jobs 0.8.0 and the aiqg-dashboard-be release whose simulator writes the 016 columns are deployed)"
echo ""
echo "Verify with:"
echo "  kubectl exec -n $NAMESPACE statefulset/timescaledb-shared -- psql -U tas_events_rw -d tas_events -c '\\d+ events'"
echo "  kubectl exec -n $NAMESPACE statefulset/timescaledb-shared -- psql -U tas_events_rw -d tas_events -c 'SELECT * FROM timescaledb_information.continuous_aggregates'"
