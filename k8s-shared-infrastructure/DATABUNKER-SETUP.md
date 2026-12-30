# Databunker setup (token vault for AIQG `tokenize` rules)

`databunker.yaml` runs Databunker and a Postgres of its own in `tas-shared`.
The AIQG gateway writes one record per token to it when an enforcing policy
bundle has a `tokenize` rule. What that rule does is in
`data-models/aiqg/routing-decision.md`, "Step 8, as built".

Nothing in this directory holds a key. Two Secrets are created by hand, once.

## 1. Check it is not already running

```bash
kubectl get deploy,sts,svc -A | grep -i bunker
```

## 2. Create the vault's Secret

Generate the three values and keep the master key somewhere safe **outside the
cluster**. Every record is encrypted with it. If it is lost, the vault cannot
be read, and there is no recovery.

```bash
MASTERKEY=$(openssl rand -hex 24)
```

```bash
ROOTTOKEN=$(uuidgen | tr 'A-Z' 'a-z')
```

```bash
PGPASS=$(openssl rand -hex 24)
```

```bash
kubectl -n tas-shared create secret generic databunker-secret \
  --from-literal=masterkey="$MASTERKEY" \
  --from-literal=roottoken="$ROOTTOKEN" \
  --from-literal=postgres-password="$PGPASS"
```

The master key must be exactly 48 hex characters and the root token a UUID.
Databunker refuses anything else.

## 3. Apply

```bash
kubectl apply -f k8s-shared-infrastructure/databunker.yaml
```

```bash
kubectl -n tas-shared rollout status deploy/databunker
```

The init container creates the tables and registers the root token on the
first run. On later runs it logs `Database is alredy initialized.` (their
spelling). It exits 0 even when it fails, so if the pod never becomes ready,
read the init container's output in Loki first
(`{namespace="tas-shared", container="init"}`).

## 4. Check it answers

From a pod in the `tas-llm-router` namespace (the NetworkPolicy admits no
other namespace):

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://databunker.tas-shared.svc.cluster.local:3000/status
```

`200` means it is up.

## 5. Give the gateway its key and the vault

In the gateway's namespace. `key` is the gateway's own tokenizing key, not
Databunker's master key: tokens are a keyed hash of tenant and value.

```bash
TOKENIZE_KEY=$(openssl rand -hex 32)
```

```bash
kubectl -n tas-llm-router create secret generic llm-router-tokenize \
  --from-literal=key="$TOKENIZE_KEY" \
  --from-literal=vault-url="http://databunker.tas-shared.svc.cluster.local:3000" \
  --from-literal=vault-api-key="$ROOTTOKEN"
```

```bash
kubectl -n tas-llm-router rollout restart deploy/llm-router-aiqg
```

The gateway logs `Tokenization enabled for tokenize rules` with `vault=true`
at boot. Keep `key` safe as well: changing it changes every token, so values
tokenized before the change stop matching new ones.

## What was verified, and what was not

Verified on 2026-12-30, outside the cluster: Databunker 0.8.45 built from
source, on PostgreSQL 16, started with exactly the config in the ConfigMap
(`-init` twice, then `-start`). The gateway's vault client stored and read
tokens against it, a full request went through the gateway with it as the
vault, and the stored values were encrypted at rest.

Not verified: these manifests have not been applied to a cluster. The image,
the init container, the probes, the PVC and the NetworkPolicies are untested
there.

## Operating notes

- **Backups.** The vault's data is the `data-databunker-postgres-0` volume.
  It is not in any backup job yet. A backup is only useful together with the
  master key.
- **Audit.** Databunker records each read and write in its own `audit` table
  and keeps it 12 months.
- **Removing a value.** `DELETE /v1/user/login/<tenant>.<token id>` with the
  root token removes one record. Nothing in AIQG calls it yet.
- **Root token.** The gateway uses Databunker's root token because the open
  source edition has no narrower credential for this API.
