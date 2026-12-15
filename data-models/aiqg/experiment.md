# Experiment (AIQG Experiments Runner)

Data model for the AIQG **Experiments runner** — split a cohort of live LLM
traffic across variants and measure the outcome. Authoritative design:
[`tas-llm-router/docs/AIQG-EXPERIMENTS-RUNNER.md`](https://github.com/Tributary-ai-services/tas-llm-router/blob/main/docs/AIQG-EXPERIMENTS-RUNNER.md).

Owned by **aiqg-dashboard-be** (PostgreSQL, `aiqg` schema). The gateway
(**tas-llm-router**) reads active experiments via `/internal/experiments` and
assigns/reroutes; the **Spark aggregator** lands per-variant metrics in
TimescaleDB.

## Tables (migration `011_experiments.sql`)

```
aiqg.experiment
  id            UUID PK
  tenant_id     UUID            -- isolation boundary; experiments never cross tenants
  name          TEXT
  description   TEXT
  status        TEXT            -- draft|dry_run|running|paused|completed|archived (CHECK)
  cohort        JSONB           -- eligibility matcher (below)
  cohort_origin JSONB           -- where the cohort came from, when resolved from a Lab segment (migration 083; below)
  assignment    JSONB           -- sticky-key config (below)
  guardrails    JSONB           -- max_traffic_pct + stop_on + min_samples (below)
  starts_at     TIMESTAMPTZ     -- optional schedule window
  ends_at       TIMESTAMPTZ
  created_by    TEXT            -- Keycloak sub
  created_at    TIMESTAMPTZ
  updated_at    TIMESTAMPTZ

aiqg.experiment_variant
  id            UUID PK
  experiment_id UUID FK → experiment(id) ON DELETE CASCADE
  key           TEXT            -- "control" = baseline (empty override); UNIQUE(experiment_id,key)
  weight        INT             -- split share; weights across an experiment sum to 100
  override      JSONB           -- what this arm changes (below)

aiqg.experiment_transition          -- audit trail of every lifecycle move
  id, experiment_id, from_status, to_status, actor, reason, at
```

## JSONB shapes (gateway-interpreted)

```jsonc
// cohort — empty fields match anything; set fields AND across, OR within a list
{ "url_path": "^/v1/chat",           // RE2 (go-aiqg-matcher; stored substrings migrated with QuoteMeta)
  "source_app": ["checkout"],         // TAS-Source-App / token source_app
  "model": ["gpt-4o"],                // REQUESTED model (pre-override)
  "workflow_type": ["rag"],           // classified workflow
  "labels": { "locale": ["fr-CA", "es-US", "en-CA"] } }
                                      // caller's TAS-Labels: OR within a key, AND across keys; a request
                                      // without the key never matches. locale / target_locale = the
                                      // request's one locale (target_locale first, '_' read as '-').
// Cohorts are validated on create/patch against matcher.GatewayCohort (400 invalid_cohort);
// vendor and customer_header_match are never supplied by the gateway, so they are refused.
// The gateway decodes a cohort strictly: an unknown field makes the experiment claim NOTHING.

// cohort_origin — set by the server when the create asked for a Lab locale group
// (request: "cohort_origin": {"kind":"locale_group","tier":"high","pack":"ev-localization"}).
// The group's member locales are resolved from the tier table and stored EXPLICITLY in
// cohort.labels.locale, so a later tier-table edit never moves a running experiment.
{ "kind": "locale_group", "tier": "high", "pack": "ev-localization",
  "label": "Translates well on any model", "locales": ["en-CA", "es-US", "fr-CA"],
  "resolved_from": "simulate.LocaleTier", "resolved_at": "2026-12-11T21:00:00Z" }
// A cohort patch that changes the locales clears cohort_origin. A body tenant_id naming
// another tenant is 403 cross_tenant.

// assignment — sticky bucketing
{ "key_source": "conversation",       // conversation|user|flow|principal|ip|request
  "salt": "v1" }                      // decorrelates assignment across experiments

// guardrails
{ "max_traffic_pct": 5,               // eligible share; rest left untouched (≤ tenant ceiling 50)
  "min_samples": 100,                 // both arms need ≥ this before auto-stop can trip
  "stop_on": { "error_delta": 0.02,   // pause if variant err > control + 2pp
               "latency_factor": 1.5, //   or variant p95 > control × 1.5
               "cost_factor": 2.0 } } //   or variant avg cost > control × 2

// variant.override — a TYPED SET OF AXES; an experiment varies one (rarely more)
{ "model": "gpt-4o-mini",             // model swap (canonical) — reroutes via model→provider
  "params": { "temperature": 0.2, "top_p": 1, "max_tokens": 256 } }
// (system_prompt / prompt_template_id / policy_bundle_id / gatekeeper_profile axes: design §3, not all wired)
```

## Lifecycle (§8)

```
draft → dry_run → running → paused → completed → archived
```
- **dry_run** — gateway ASSIGNS variants + stamps `experiment_id`/`experiment_variant`
  on events, but does NOT reroute (everyone routes to control). Safe pre-flight.
- **running** — live split; the variant's override is applied before `Router.Route`,
  within `max_traffic_pct`; auto-stop armed.
- **paused** — all traffic → control (manual transition or auto-stop trip).
- `dry_run → running` is the only transition that changes production routing.
- Cohort/assignment/variants are **immutable once past draft/dry_run** (a live split's
  control vs variant populations must come from one claimed population).

## Assignment (deterministic, sticky)

```
key     = first non-empty of the key_source ladder, ending at a per-request id
bucket  = crc32(experiment_id + ":" + salt + ":" + key) % 10000
eligible band = max_traffic_pct × 100 buckets; bucket ≥ band → untouched (route normally)
variant = walk cumulative variant weights across the eligible band
```
Same identity → same variant for the experiment's life (no mid-conversation flips).
v1 **collision rule**: the first matching cohort (by `created_at`) claims a request;
it participates in that experiment only (claim-on-match).

## Attribution on events

A claimed request's response event carries `experiment_id` + `experiment_variant`
(promoted to the Loki line and projected into `aiqg.event_metrics` columns by the
Spark aggregator). Per-variant results — requests, error rate, avg cost, p95
latency, avg CLEAR composite — come from `GROUP BY experiment_variant` over
`event_metrics` (`GET /api/v1/experiments/{id}/results`), and feed the auto-stop
evaluator.

## API (aiqg-dashboard-be)

```
GET    /api/v1/experiments                  list (tenant-scoped)
POST   /api/v1/experiments                  create (draft)
GET    /api/v1/experiments/{id}             detail
PATCH  /api/v1/experiments/{id}             edit (cohort/variants only in draft/dry_run)
POST   /api/v1/experiments/{id}/transition  { to, reason }  (§8 state machine enforced)
DELETE /api/v1/experiments/{id}             archive (soft)
GET    /api/v1/experiments/{id}/results     per-variant metrics (?days=, default 7)
GET    /api/v1/experiments/{id}/transitions audit trail
GET    /internal/experiments?tenant=…       gateway cache-load (Internal-Auth)
```
Validation: ≥2 variants, exactly one `control`, weights sum to 100, `max_traffic_pct`
≤ tenant ceiling.

**Lab access on writes** (model-selection-lab.md BE-7, aiqg-dashboard-be#368;
Plan #23 B7). `POST /experiments`, `PATCH /experiments/{id}`,
`POST /experiments/{id}/transition` and, since B7, `DELETE /experiments/{id}` need
Lab access: the admin role (`ADMIN_MANAGEMENT_ROLE`, default `aiqg-admin`),
`LAB_ROLE` (default `aiqg-lab`), or modelling access switched on for a unit the
caller is in or below (org-structure-and-attribution.md §8.1.3) — the same rule
`GET /api/v1/me` reports as `lab_access`. A blank setting falls back to the
default role, never to everyone. Without it the write is refused before any lookup:

```json
403 {"error":{"code":"lab_access_required",
      "message":"Creating an experiment needs Lab access: the aiqg-lab role (or an administrator), or modelling access switched on for your team. An administrator can grant aiqg-lab in Settings ▸ Admin; an org owner or admin can switch on modelling access for a team, which covers its sub-teams, in Settings ▸ Organization."}}
```

A body whose `guardrails.shadow_eval_pct` is above 0 gets the same code with a
message naming the shadow comparison, because shadow replays are billed. The
reads are not gated. `DELETE` (archive) was left open by BE-7 so a non-Lab admin
could stop an experiment; B7 gates it, since an org owner or admin can always
switch modelling access on for themselves. The routes are home-only for the
multi-org viewer, so the roles and unit grants checked are the caller's own. The gateway's `GET /internal/experiments` (Internal-Auth) and the
auto-stop worker (store call, not HTTP) are unaffected.

## Shadow results: the `pairwise` block (model-selection-lab.md BE-3, BE-4)

`GET /experiments/{id}/results` carries, on **every** non-control variant, a
`pairwise` block built from that arm's `judge_pairwise` rows (the gateway's
shadow replays, `response-feedback.md`). That includes a variant that is not
shadowed at all, and a variant seen only in the data (renamed or removed from
the config). `overlayPairwise` builds a block for every key except `control`.
An arm with no rows gets an all-zero block that needs the full minimum.
(The doc comment on `overlayPairwise` used to say `null` means "not a shadowed
arm"; the code never did that, and the comment was corrected in AIQG-138.)

`pairwise` is `null` only:

- on the `control` row, which every pair is judged against;
- when the pairwise store is not configured;
- when the pairwise read fails (logged as a warning; the rest of the results
  are still served).

**An all-zero block does not say whether the arm is shadowed.** "Not shadowed"
and "shadowed, no rows yet" look the same in the block. Use the experiment's
own config to tell them apart:

| Experiment | `pairwise` block | Read it as |
|---|---|---|
| `guardrails.shadow_eval_pct > 0` | all zero | shadowed, collecting |
| any | `pairs > 0` | shadowed (the rate may have been set back to 0 since) |
| `shadow_eval_pct` 0 or absent | all zero | not shadowed |

aiqg-ui uses `guardrails.shadow_eval_pct > 0 || pairs > 0`. An arm whose
every replay was truncated has `pairs` 0 but `truncated_excluded > 0`, so a
reader that must not call it "not shadowed" should check that count too.

```json
"pairwise": {
  "pairs": 64,                 // non-truncated comparisons = preferred + tied + not_preferred
  "decided": 58,               // preferred + not_preferred: ties excluded
  "preferred": 21,             // the judge preferred the variant (value 1)
  "tied": 6,                   // value 0.5, reported, never counted as half a win
  "not_preferred": 37,         // the judge preferred control (value 0)
  "truncated_excluded": 2,     // variant cut off at the cap: excluded from everything above
  "minimum": 30, "enough": true, "needed": 0,     // on decided pairs
  "comparison": {              // null below the minimum
    "method": "exact_binomial_sign_test",
    "verdict": "worse",        // better | worse | no_detectable_difference
    "p_value": 0.0479,
    "decided": 58,
    "n_for_10pt_gap": 194,     // decided pairs to detect 60% vs 50%, α 0.05 two-sided, 80% power
    "n_for_5pt_gap": 783
  },
  "tokens": {                  // both arms on the SAME prompts: rows carrying both arms' usage
    "pairs": 60, "minimum": 30, "enough": true, "needed": 0,
    "candidate": {"mean_input_tokens": 420, "mean_output_tokens": 140},   // null below minimum
    "control":   {"mean_input_tokens": 420, "mean_output_tokens": 150}
  },
  "latency": {                 // both arms' latency (tas-llm-router BE-4); always an object
    "pairs": 0,                // rows carrying BOTH arms' latency; 0 on rows recorded before BE-4
    "minimum": 30, "enough": false, "needed": 30,
    "candidate": null,         // {"median_ms": …, "p95_ms": …} once pairs ≥ 30; null until then
    "control": null
  }
}
```

`tokens` and `latency` are always objects, never null, even on an all-zero
block. Their `candidate` and `control` are null below 30 pairs, and `pairs`
counts only non-truncated rows carrying both arms' figure, so an experiment
whose replays predate #183 (tokens) or BE-4 (latency) shows `pairs` 0 there
however many comparisons it has. `comparison` is null below 30 decided pairs.

**The test.** Ties carry no information about which answer is better, so the
comparison runs on decided pairs only: the exact two-sided binomial sign test of
P(win) = 0.5, `p = min(1, 2·P(X ≤ min(k, n−k)))`. "better"/"worse" need
p < 0.05; otherwise "no_detectable_difference", which means the evidence cannot
separate the arms at this n, not that they are equal. The gap sizes use the
normal approximation to the one-sample binomial test. Code:
`aiqg-dashboard-be internal/handlers/pairwise_stats.go`.

**Scope.** Over all of the experiment's shadow rows (no `days` bound), like
`pairwise_win_rate` and the judge columns beside it; simulated rows excluded.

**`pairwise_win_rate` is deprecated, with its definition unchanged.** It is
the mean of the 0/0.5/1 preferences, so a tie counts as half a win and pulls the
rate towards 0.5, the non-inferior side. It stays on the wire for existing
readers (aiqg-ui's "Win vs ctrl" column), but since AIQG-136 the verdict no
longer reads it. Read `pairwise` above, and `verdict.variants[].pairwise` below,
instead. `pairwise_samples` counts every `judge_pairwise` row, ties and
truncated replays included.

## The verdict (`verdict` on `GET /experiments/{id}/results`)

Per non-control variant, a ship/no-ship recommendation against control:
`promote` | `hold` | `reject` | `insufficient`. Code:
`aiqg-dashboard-be internal/handlers/verdict.go` (`evalVariant`,
`chooseQuality`).

**Gates, in order.**

1. Each arm needs ≥ 30 requests in the `days` window, else `insufficient`.
2. Quality evidence is chosen by the rule below. If quality is still
   collecting, `insufficient`.
3. Quality must be non-inferior: the primary signal's delta ≥ −0.05, and for
   extraction experiments the CLEAR Efficacy and Assurance deltas too. Else
   `reject`.
4. The objective (cost, latency, or savings on a cost basis) must improve by
   ≥ 5% for `promote`. 5% worse, or flat, is `hold`. A two-sample z-test on the
   objective mean sets `significance` (`clear` at p < 0.05, else
   `directional`), and only a `clear` promote is named in the recommendation.

**Quality: pointwise first, pairwise on decided pairs (AIQG-136,
model-selection-lab.md D6).** The W1 human-agreement study (2026-10-05) found
pointwise grading more accurate than pairwise on the comparisons each decides
(~71% for the live grader; pairwise 57.5–60%, indistinguishable from a coin at
n=40), against a single-human ceiling of about 84%. Until AIQG-136 the verdict
ranked pairwise first and averaged the preferences with ties as half a win.

| Step | Condition | Primary `quality_metric` | `quality_delta` | Regressed when |
|---|---|---|---|---|
| 1 | ≥ 30 judged answers on both arms | `judge` | variant mean − control mean | delta < −0.05 |
| 2 | step 1 holds and ≥ 30 decided shadow pairs | (pairwise corroborates) | — | sign test `worse` → `hold`, "signals disagree", not `reject` |
| 3 | step 1 fails, ≥ 30 decided shadow pairs | `pairwise_decided` | preferred / decided − 0.5 | delta < −0.05 **or** sign test `worse` (p < 0.05) |
| 4 | judged answers on both arms, or any shadow rows, but neither at its minimum | `judge` or `pairwise_decided` | as above, informational | — (`insufficient`, "collecting quality evidence") |
| 5 | otherwise, CLEAR composite on both arms | `clear_composite` | composite delta / 100 | delta < −0.05 |
| 6 | otherwise | `none` | 0 | — (promote reads "no quality signal yet") |

Ties never enter the test. An arm whose shadow comparisons are all ties has 0
decided pairs, so it is collecting (step 4), never non-inferior. Step 4 also
means a weaker tier does not decide while a stronger one is still collecting.

`quality_metric: "pairwise"` (the half-win mean) is no longer produced;
`pairwise_decided` is a new value, so no reader sees a redefined number under
the old name.

**Per-variant fields added by AIQG-136.**

```json
"judge_variant_samples": 212,  // judged answers behind a judge delta; 0 otherwise
"judge_control_samples": 230,
"pairwise": {                  // null when the variant has no shadow rows
  "role": "corroborating",     // primary | corroborating | not_used
  "preferred": 21, "tied": 6, "not_preferred": 37,
  "decided": 58,               // ties excluded
  "needed": 0,                 // decided pairs still needed for the minimum (30)
  "separation": "worse",       // better | worse | no_detectable_difference; "" below the minimum
  "p_value": 0.0479            // exact sign test; −1 when not run
}
```

**Latency fields on the shadow row.** Since BE-4 the gateway adds
`shadow.variant_latency_ms` (the replay's provider call) and
`shadow.control_latency_ms` (control's vendor time on the request the user got,
from the forward to the vendor to the last chunk, or to the response for a
non-streamed one; it includes retries and fallback, the replay does not). Each
is omitted when not measured. dashboard-be stores them only once it declares
them (`internal_judge.go` `shadowEconomics`), so a router that sends them first
loses them silently, never errors.

## Related

- [`response-event.md`](./response-event.md) — `experiment_id`/`experiment_variant` fields.
- [`aggregated-metrics.md`](./aggregated-metrics.md) — the per-variant rollup dimension.
- [`route-rule.md`](./route-rule.md) — cohort matchers + `priority` model reused conceptually.
- [`response-feedback.md`](./response-feedback.md) — explicit-feedback gold signal joined per variant (quality objectives).
