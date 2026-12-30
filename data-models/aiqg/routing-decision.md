# AIQG Routing Decision — design & implementation plan

---

**Metadata**

```yaml
service: aiqg-dashboard-be + tas-llm-router
model: AIQGRoutingDecision
database: PostgreSQL (aiqg schema)
version: 1.0.0
last_updated: 2026-08-19
status: proposed (additive; no existing type, endpoint or column changes shape)
spec_refs: source-spec-v0.2.md §3.5.2 (route-attached policy / resolution order)
plan_ref: build-vs-reuse.md §2.5 (routes), §7.5 (MVP vs Phase-2 matchers)
supersedes: nothing — extends route-rule.md §2 resolve response
```

---

## 1. Summary

Today a route rule resolves to **a policy bundle**. This proposes it resolve to a
**routing decision** — the bundle *plus* where the request should go, what to do
when that fails, and which candidates are eligible at all — and fixes the order
in which routing, experiments and the router's global strategy compose.

Nothing here changes an existing field's shape or meaning. Every addition is
optional; absent means today's behaviour exactly.

### 1.1 What is changing

| # | Change | Why | Size |
|---|---|---|---|
| 1 | **One matcher language**, shared by route rules and experiment cohorts | `url_path` is a regex in one and a substring in the other — the same matcher selects different traffic | M |
| 2 | **`target`** — resolve returns a provider/model, wiring the dead `provider_override` column | Routing cannot steer execution at all today | S |
| 3 | **`health` + `budgets`** — per-target cooldown, ratio-based retry budget, 429 ≠ outage | A failing provider is retried at full rate on every request | M |
| 4 | **`fallback.chain` + `constraints`** — ordered failover tiers, compliance-constrained | Fallback is one global boolean; a tenant's forbidden vendor is unexpressible | M |
| 5 | **`affinity` + session `epoch`** | Switching providers silently destroys vendor prompt caches | M |
| 6 | **`selection`** — `expected_cost`, weights, `p2c_ewma` | Cost routing prices output at `max_tokens`, the ceiling | M |
| 7 | **`switching`** — hysteresis and dwell | Without it, an expected-cost router flaps and pays the cache re-warm twice | S |
| 8 | **`signals`** — CLEAR floors and gates as routing inputs | We measure quality and compliance outcomes and use them only for dashboards | L |
| 9 | **`limits`** — per-model context/output caps | Context windows are hardcoded in provider source | S |
| 10 | **`enforcement`** — Stage 4.1 | Bundles can display `block` while nothing blocks | L |

### 1.2 What is deliberately *not* changing

- **Composite CLEAR stays a reporting number, not a routing input.** Decided
  2026-08-19. Its weights are a presentation choice, coverage varies by model,
  and equal weighting trades a dollar against a quality point 1:1. Routing uses
  named dimensions with named thresholds (§5.8).
- **Token-based rate limiting** belongs with quotas and spend governance.
- **Quality *cascades*** (cheap model first, escalate on low confidence) change
  which answer the customer receives — that belongs behind the same gate as
  enforcement, not in a routing contract.
- **The experiment → policy-bundle override axis** stays unwired. A test must not
  be able to relax a compliance policy.

---

## 2. Why now

Three subsystems already answer *what should happen to this request*, with three
matcher languages and no defined precedence:

| system | matches on | decides | runs in |
|---|---|---|---|
| route rules | url_path, model, vendor, source_app, workflow_type, header | which policy bundle | `aiqg-dashboard-be` |
| experiments | url_path, source_app, model, workflow_type | model swap + params | `tas-llm-router`, at routing time |
| router strategy | *nothing* — global config | provider choice + fallback | `tas-llm-router` |

`model`, `source_app`, `workflow_type` and `url_path` each appear in two of the
three. Nothing states what happens when a route rule targets Anthropic, an
experiment swaps to a GPT variant, and cost-optimised strategy prefers a third.

**The cost of waiting is rework, not risk.** Enforcement (Stage 4.1), fallback
policy and the model registry are each about to be built against the current
bundle-only shape, and would then have to be reworked when it grows.

---

## 3. The evidence

> **Decisions taken while building this, each with what would reverse it, are in
> [`routing-decisions-log.md`](./routing-decisions-log.md).**
>
> **Later measurements that changed the design live in
> [`routing-measurements.md`](./routing-measurements.md)** — including the
> discovery that our own verification probes were the only `gpt-4o-mini` traffic
> in the store, and that 47% of responses are truncated at `max_tokens`. Read
> that before trusting any default derived from event data.

Every figure below is measured on our own system. Method and queries in
Appendix C.

### 3.1 What exists today

| capability | state | evidence |
|---|---|---|
| Policy bundle resolution | **live** | `source=route_rule` proven for tenant `65ea3247` |
| Policy **enforcement** | **built** (step 8; was *not built* when this table was written) | `tas-llm-router/internal/server/enforcement.go`, `tokenize.go`. See "Step 8, as built" in §7. |
| A/B model testing | **live**, separate surface | `experiments.NewResolver`, `server.go:513/545` |
| Provider fallback | **live**, global only | `internal/routing/router.go`; `fallback_enabled` is process-wide |
| Per-rule provider steering | **dead column** | `provider_override` stored, CRUD'd, validated — never returned, never read |
| Context windows | **hardcoded** | `anthropic/provider.go:88` = 200000; `openai/provider.go:88` = 128000 |
| Vendor prompt-cache control | **measurement only** | `cachePrefixHash` probe exists; #100 — router drops client `cache_control` |
| Model registry | **unbuilt** | tas-llm-router #2–#6 open |

### 3.2 Cost routing prices the wrong thing

`EstimateCost` in both providers estimates output as **`max_tokens` — the
ceiling** (`anthropic/provider.go:312`), defaulting to a literal 100 when unset.
Output is **90–99% of the bill**:

| model (single_turn_qa) | n | avg in | avg out | $/req | output share |
|---|---|---|---|---|---|
| `claude-opus-4-6` | 33 | 31.0 | **452.4** | 0.034395 | 99% |
| `claude-haiku-4-5` | 1258 | 32.8 | **61.6** | 0.000273 | 90% |
| `gpt-4o-mini` | 48 | 13.9 | **48.0** | 0.000031 | 93% |

Same workflow, near-identical input, a **7.3× verbosity spread**. Cost routing
optimises the 8% it can see and guesses the 92% that decides the bill.

### 3.3 Switching a provider throws away a paid-for cache

Anthropic prices a cache write at **1.25×** base input and a read at **0.10×**,
so abandoning a warm prefix costs `(1.25 − 0.10) × p_in × prefix_tokens` as a
one-off. At our measured 3,324-token RAG prefix that is **$0.00306**, against a
cached request costing **$0.000486**:

| per-request saving | further requests needed to break even |
|---|---|
| 5% | **126** |
| 10% | **63** |
| 25% | 25 |
| 50% | 13 |

The default TTL is **five minutes**. A 10% cheaper route must attract 63 more
requests from the same conversation inside five minutes before it is actually
cheaper.

### 3.4 CLEAR is measured but not yet usable for routing

| model | n | efficacy cov. | efficacy | assurance | reliability | composite |
|---|---|---|---|---|---|---|
| `claude-haiku-4-5` | 1864 | 88% | 70.2 | 92.6 | 100.0 | 91.3 |
| `gpt-4o-mini` | 114 | 96% | 87.9 | 100.0 | 100.0 | 97.6 |
| `claude-opus-4-6` | 33 | 100% | **100.0** | **100.0** | **100.0** | **67.0** |
| `gpt-4o` | 5 | 60% | 86.7 | 100.0 | 100.0 | 98.4 |

Three problems, all fixable. Composite renormalises over whichever dimensions
were present (`equal-weight-non-nil` on **100%** of 2,042 events; coverage
60–100% by model). Composite is dominated by cost — Opus scores 100 on all three
quality dimensions and lands at 67. And efficacy is contaminated by our own
synthetic traffic: it is finish-reason-only, and our probes truncated at
`max_tokens` 5 and 64, scoring 60.

---

## 4. Composition order

**Resolution decides · experiments overlay · the router executes · enforcement
applies.** Each stage may only narrow or replace what the previous produced, and
each stamps its identity on the event.

```
1. RESOLVE   (dashboard-be)  matcher → {bundle, target, selection, fallback,
                                        affinity, health, budgets, limits,
                                        constraints, signals}
2. OVERLAY   (gateway)       a running experiment may replace target.model / params
3. EXECUTE   (gateway)       affinity → selection → attempt → health/budgets → fallback.chain
4. ENFORCE   (gateway, 4.1)  bundle rules applied per enforcement.mode
```

| decision | set by | beaten by |
|---|---|---|
| policy bundle | explicit header → route rule → tenant active → default | nothing |
| provider/model target | route rule `provider_override` | a running experiment's `override.model` |
| affinity | route rule | `ttl` expiry or `on_break: allow_switch` |
| selection strategy | route rule, else global config | affinity |
| params | caller | experiment `override.params` |
| context/output caps | model registry, then `limits` | nothing |
| fallback chain | route rule | `constraints` — a denied vendor is removed |

Four rules follow, each preventing a specific failure:

- **An experiment may override `model`, and only `model`** — a test must not
  quietly relax a compliance policy.
- **Fallback never crosses a policy boundary** — chain entries are validated
  against `constraints` at write time, not discovered during an outage.
- **Affinity outranks selection** — a warm cache is worth more than a marginally
  cheaper provider (§3.3).
- **Global strategy is the floor** — no `target`, no `selection` means exactly
  today's behaviour.

---

## 5. What we are adding

### 5.1 One matcher, not two

Route rules and experiment cohorts share four field names with different
semantics — `url_path` is an **RE2 regex** in a rule and a **substring** in a
cohort. Two operators writing "the same" matcher select different traffic; they
agree on `/v1/chat` and diverge the moment anyone types `.` or `*`.

One schema, one evaluator, RE2 throughout: substring cannot express anchoring, so
a cohort keyed on `/v1/chat` also claims `/v1/chat_admin`, while regex can
express substring. Absent field = no constraint; lists OR within, AND across;
malformed regex **fails closed**; unknown fields **rejected**.

**Migration is a rewrite, not a dual-write.** Measured: 9 experiments (7
archived, 1 dry_run, 1 draft), 18 variants, **0 running**. Stored cohorts convert
in place — `url_path` substring → `regexp.QuoteMeta(substring)`, preserving
today's behaviour exactly rather than guessing intent. Archived experiments
migrate too; they are read for historical attribution. *If this lands after
experiments carry real traffic, this section is void and route-rule.md §10.3's
dual-write path applies.*

The evaluator must be a **shared library**: matching runs in dashboard-be at
resolve time and in the gateway at routing time, and a duplicated matcher is how
the two semantics diverged. `tas-llm-router` already consumes
`aether-shared/go-events` and `Gatekeeper` as siblings.

### 5.2 `target` — resolution steers execution

`provider_override` already exists in schema, store, API and UI, and is now
validated. It is never returned by the resolver and never read by the gateway.
Returning it as `target.provider` converts a dead column into proof that the
contract works, using one field and no new storage.

`target` is a struct rather than a string because a decision must record *which
rung decided* — an explicit header, a route rule and global strategy carry
different audit meanings, exactly as `resolved_policy_bundle_source` already does.

**Provider names (Plan #23 R5, 2026-12-05).** Every provider a rule names —
`provider_override`, a `fallback.chain[].provider`, a `selection.weights` key —
is a provider the gateway serves, by its configured name (tas-llm-router
`providers.list`), not one of a hardcoded pair. aiqg-dashboard-be validates them
at write time against the gateway's catalogue (`/v1/models` + `/v1/providers`);
a name the gateway does not serve is a 400 naming what is configured, and with
the catalogue unreachable a well-formed name is accepted (the same degradation
as chain model checks). `provider_override` is stored lower-cased. The gateway
also lower-cases names from rules (pin, chain tiers, weight keys) before
matching them, because its provider map is keyed by the lower-case configured
name and an exact match would skip `Mistral` silently. See
[provider-credentials §11](./provider-credentials.md#11-named-providers-plan-23-r4r5-2026-12-05)
for how BYOK keys follow each provider through a fallback.

### 5.3 `health` + `budgets` — the resilience primitives

```jsonc
"health": {
  "eject_after":     {"consecutive_errors": 5, "error_rate_pct": 50},
  "ejection_window": "30s",
  "half_open_after": "60s",
  "treat_429_as":    "backoff"     // backoff | unhealthy
},
"budgets": {
  "retry_ratio_pct": 20,           // share of active requests, not a per-request count
  "max_attempts":    2,
  "hedge_after_ms":  null          // null = off; a hedge DOUBLES cost
}
```

- **`treat_429_as: backoff` by default** — a throttled provider is healthy, just
  not for us right now, and `retry-after` says exactly when. Ejecting on 429
  discards capacity that returns in seconds.
- **Retry budget as a ratio** — fixed per-request retries are what turn a partial
  outage into a full one, and here the blast radius is billed.
- **Hedging off by default** — it halves tail latency, doubles cost, and
  guarantees a prompt-cache miss. Defensible for a short interactive call,
  indefensible for a 3,324-token RAG call.

### 5.4 `fallback.chain` + `constraints`

> **Fixed 2026-12-06 (AIQG-134), behind a rollout switch.** The R5 audit
> (2026-12-05) found the chain walk off the live completion path: tas-llm-router's
> `completeWithFallback` (#153) — which also carried step 7's limits and output
> caps and the served-affinity record — was reachable only from a handler nothing
> called, while every route used a path that knew only the caller's
> `fallback_config`. Every completion route (`/v1/chat/completions`,
> `/v1/completions`, `/v1/messages`, `/v1/responses`, buffered and streamed) now
> runs one function, `execute` (`internal/server/fallback.go`), and a handler test
> plus a source test fail if a route bypasses it. The rule's chain and limits
> apply where the gateway's route-rule execution switch is on —
> `AIQG_ROUTE_RULE_EXECUTION_ENABLED` (every tenant) or
> `AIQG_ROUTE_RULE_EXECUTION_TENANTS` (listed tenant ids) — and it is **off by
> default**, because turning it on also checks every request against its model's
> advertised window and output ceiling, rule or no rule. Constraints and affinity
> recording are not behind it.

Ordered tiers rather than a booleanOrdered tiers rather than a boolean, with every entry validated against the
tenant's compliance constraints at write time.

```jsonc
"fallback":    { "chain": [{"provider":"anthropic","model":"claude-haiku-4-5-20251001"},
                           {"provider":"openai","model":"gpt-4o-mini"}],
                 "on": ["vendor_error","timeout","context_overflow"] },
"constraints": { "deny_vendors": ["…"], "require_zdr": false }
```

`constraints` is compliance **as declared**; §5.8's assurance gate is compliance
**as observed**. Together they make "fallback never crosses a policy boundary"
enforceable rather than aspirational.

**Precedence over the caller's `fallback_config`.** A request may also carry
the gateway's older request-level `fallback_config` (walk every other registered
provider with the caller's model). When a matched rule's chain applies to the
request, the chain **replaces** `fallback_config`; the two never combine, and
after an exhausted chain the request fails rather than continuing into
`fallback_config`. This follows from §4 — resolution decides, and later stages
may only narrow or replace — and from what each mechanism is: the chain is the
operator's declared plan (named tiers, each with its own model, advancing only on
the classes in `fallback.on`), while `fallback_config` advances on any error and
carries a model the next vendor may not serve. Appending it after the chain would
extend the operator's plan with targets they never chose, on failures they said
must not advance. `routing_reason` records `request fallback_config not used:
this route rule's fallback.chain takes precedence`. With no rule chain applying,
`fallback_config` runs as before, now also refusing vendors that `constraints`
deny. The caller's `retry_config` (same target again) still governs the primary
attempt in both cases.

**Streaming.** Failover is only safe before the first byte reaches the client.
When there is somewhere to fail over to, a stream attempt is held until the
vendor's first frame: a refused stream, a first frame that is an error, or a
stream that closes empty is still a pre-first-byte failure and advances the
chain. Any other first frame commits the stream; a later error is relayed as the
dialect's error event and never switches provider mid-answer.

**BYOK.** Each tier on another provider resolves that provider's own key
(Plan #23 R4): the stored key for it, else the shared key if the tenant allows
it. A BYOK-only tenant with no key for a tier skips the tier (`skipped tier n:
BYOK-only account with no stored <provider> key`) — the customer's key for one
vendor is never sent to another.

**What the event records.** A served tier restamps `vendor` and `model` to the
tier that served. When the provider changed, it adds `routed_vendor` and
`fallback_from` (every provider NAME that failed or was skipped, in order); the
response log line promotes both so B4's vendor-switch feed can filter on them.
Every hop — same-provider ones included — is in `fallback_hops`
(`provider`, `model`, `outcome`, `class`), and both events carry
`requested_model`/`requested_vendor`, so a model-level chain
(`openai/gpt-3.5-turbo` → `openai/gpt-4o-mini`) is visible as
`requested_model != model` (AIQG-139, [response-event](./response-event.md)
1.6.0). `routing_reason` carries `fallback tier n: <from> → <provider>/<model>
on <class>` per hop, and is on the event and the log line together with
`attempt_count` and `fallback_used`. `llm_router_provider_fallback_total` stays
a cross-provider counter: a same-provider hop never increments it. A response a fallback served is not written to the C1/C4 caches,
whose keys name the routed vendor and requested model.

#### Provider allowlist (`spec.providers`, Plan #24 2c, D8)

`constraints.deny_vendors` names a vendor. It cannot say "Qwen weights on a US
provider are fine, Qwen on Alibaba Cloud is not", because the weights are the
same and only the jurisdiction the text lands in differs. A **policy bundle**
can therefore carry a provider allowlist keyed on (vendor, hosting, model):

```jsonc
"providers": {
  "allow": [{"model": "qwen*"},                                  // any non-default-denied host
            {"vendor": "dashscope", "jurisdiction": "CN", "model": "qwen*"}],  // opens CN, deliberately
  "deny":  [{"region": "cn-*"}]
}
```

- **Hosting is the gateway's declaration, never the bundle's.** Each provider
  entry in the router's config declares `hosting: {region, jurisdiction}`
  (ISO alpha-2 or `SELF`). The built-in `openai` and `anthropic` are `US`.
- **Evaluation, first match wins:** a matching `deny` refuses; an endpoint in a
  default-denied jurisdiction (`CN` today) is refused unless a matching `allow`
  entry **names that jurisdiction**; a non-empty `allow` list refuses what it
  does not match; otherwise allowed. A model-only allow entry never opens a
  China-hosted endpoint. A vendor's international endpoint (Singapore) keeps
  the vendor's jurisdiction.
- **Default-deny binds with no bundle at all**, on every gateway, because it is
  the gateway's rule.
- **Per risk level** falls out of route rules: rules match `risk` in
  `TAS-Labels` and resolve to different bundles, so an allowance written on
  the informational bundle never reaches safety-critical traffic.
- **Enforced everywhere `constraints` is:** the pin, the strategy's choice,
  selection candidates, affinity, chain tiers and request-level fallback. A
  denied target is skipped with its reason on the decision; when nothing
  permitted remains the request fails with `provider_not_allowed` (HTTP 403).
- Fields: `vendor`, `jurisdiction`, `region`, `model`; any may be omitted,
  `region` and `model` take a trailing `*`; at most 50 entries per list.
  Contract: `go-aiqg-resilience` `ProviderPolicy`.

### 5.5 `affinity` — three needs, one field

"Session stickiness" covers three unrelated things:

| need | key | what breaks | cost of breaking |
|---|---|---|---|
| **prompt-cache affinity** | prefix hash | the vendor's cached prefix | §3.3 — up to 57× TTFT on self-hosted analogues |
| **assignment affinity** | conversation/user/flow | the experiment bucket | already solved by the experiment runner |
| **conversation coherence** | conversation | the assistant's voice mid-thread | a product bug, not a metric |

```jsonc
"affinity": { "key_source":"conversation", "scope":"vendor+model",
              "ttl":"5m", "on_break":"prefer_same" }
```

`ttl` defaults to 5m to match Anthropic's cache lifetime — affinity should expire
when the thing it protects expires. `key_source` reuses the experiment runner's
existing enum rather than inventing a second vocabulary.

This pairs with **#100** (`cache_control` pass-through). Neither is worth much
alone: affinity keeps requests on a provider whose cache we currently cannot
populate.

### 5.6 Session `epoch` — when a session really changed

> **Detailed specification:** [[cache-keys-and-sessions]] §4.

Long sessions wander across topics, but the three senses of "changed" have three
different answers, and only one involves topics:

| question | signal | topic drift relevant? |
|---|---|---|
| Is the vendor cache still warm? | **TTL + stable-prefix change** | **No** |
| Is our semantic cache entry valid? | per-request similarity + L2 guards | n/a |
| Is it safe to switch models? | **topic drift** | **Yes — as a seam** |

A three-hour session across eight topics keeps its vendor cache the whole time,
provided the system prompt and tool set are stable and requests stay inside the
TTL: the cache is keyed on **prefix bytes**, not meaning.

```
epoch = (stable_prefix_hash, idle_bucket)
key   = (conversation_id, epoch)
```

The epoch increments when the stable prefix changes (the cache is cold anyway) or
the idle gap exceeds `affinity.ttl` (the cache has expired). No embeddings;
`cachePrefixHash` already computes half of it.

Topic drift earns its place by inverting the usual framing — a model switch is
jarring mid-topic and nearly invisible at a boundary, so drift **schedules a
deferred switch** rather than invalidating anything. **Anti-pattern:** do not use
drift to invalidate prompt-cache affinity; it discards warm caches while leaving
genuinely stale pins in place.

### 5.7 `selection` + `switching` — expected cost, with hysteresis

```jsonc
"selection": { "strategy": "expected_cost",     // cost | expected_cost | latency | p2c_ewma | weighted | pinned
               "weights": {"anthropic": 90, "openai": 10} },
"switching": { "min_improvement_pct": 25, "dwell": "60s", "warm_cache_bias_pct": 15 }
```

`expected_cost` prices a candidate as
`in_tokens × p_in + E[out_tokens | model, workflow] × p_out`, with the
expectation **measured from our own events** and **abstaining** below a sample
floor.

> **The verbosity budget rule.** A model's verbosity budget *is* its output-price
> ratio: B beats A while `out_B/out_A < p_out_A/p_out_B`.

`gpt-4o-mini` may be **6.7×** more verbose than Haiku and still win; it is 0.78×,
and would need **451** output tokens — 9.4× its current length — to break even. A
model with a 10% price advantage has 10% of headroom.

`switching` ships **in the same step**: an expected-cost router without hysteresis
is precisely the machine §3.3 describes, and flapping pays the re-warm twice.

Two guards are not optional. **Verbosity is not quality** — unguarded, this
optimises for terseness, so it pairs with §5.8's efficacy floor. And `max_tokens`
stays in the estimate as a **cap**, because a truncated answer is what you
actually pay for.

*Canary is load balancing with a different intent*: a 90/10 weight split and a
canary rollout are the same mechanism, differing only in who watches the result —
the experiment runner's existing job.

### 5.8 `signals` — CLEAR as a routing input

```jsonc
"signals": { "min_efficacy": 70, "min_judged_efficacy": 85,
             "max_assurance_severity": "medium",
             "min_samples": 200, "max_staleness": "24h",
             "exclude_synthetic": true, "on_insufficient_data": "ignore" }
```

Four rules make this safe:

1. **Dimensions, never composite** (§1.2) — so a dashboard weighting change
   cannot silently re-route production traffic.
2. **Two loops at two timescales.** Fast signals (5xx, timeout, 429) decide
   ejection sub-second; slow CLEAR aggregates decide *eligibility* over
   minutes–days. Post-hoc scoring cannot eject; 5xx counting cannot judge quality.
3. **Floors and gates, not an optimisation target.** CLEAR filters the candidate
   set; cost and latency choose among survivors. Lexicographic, so there is no
   1:1 dollar-versus-quality trade, and it is a no-op when data is thin.
4. **Exclude synthetic traffic** — demo and experiment traffic must not score a
   vendor, which makes demo-flow attribution on events a prerequisite (§7).
   Simulated traffic (Simulate volume, `data.simulated`) is excluded on its own
   marker, since the simulator deliberately never sets `synthetic` (AIQG-135).

**Assurance first.** It is already bucketed on *worst* severity rather than count
— the code's reasoning is that "one unauthorized disclosure invalidates otherwise
perfect performance" — so it is already gate-shaped, and it complements
`constraints` exactly.

#### Floors per cell (`cell_from_labels`, Plan #24 2a)

```jsonc
"signals": { "min_efficacy": 90, "min_judged_efficacy": 85, "min_samples": 30,
             "cell_from_labels": ["target_locale", "content_type"] }
```

A rule naming `cell_from_labels` gates on the request's own cell first. The
resolver sends, beside the workflow aggregates, up to two rows per model scoped
to the request: `level: "cell"` (that locale × content type, live traffic only,
from `aiqg.model_cell_quality`) and `level: "locale_tier"` (every cell in the
locale's tier with the same content type, pooled by sample count). The gateway
reads **cell → locale tier → workflow** and takes the **first level whose evidence
clears `min_samples`** (and is not stale), never the best-scoring one: a thin,
flattering cell must not outvote a well-measured workflow figure. The level used
is recorded per candidate on the event as `signal_levels`.

- Simulated rows never gate — the same rule as `exclude_synthetic`.
- Cell rows carry no assurance of their own; they inherit the workflow row's
  worst severity for the same model, so moving to a cell can never relax the
  assurance gate.
- At cell and tier level the judged figure is the translation judge (rubric
  `translation_judge@1`), rescaled to 0–100; `min_judged_efficacy` applies to it
  as written.
- A locale outside the tier table gets no tier row and falls straight to the
  workflow.

#### Two efficacy floors, not one blended number

`min_efficacy` is **structural**: efficacy is scored from the vendor's
`finish_reason`, so it sees truncation and filtering but not incorrectness. A
fluent wrong answer that completes cleanly scores 100 against it. Measured
2026-09-24, `claude-haiku-4-5 / classification_extraction` scored **structural
100.0 against a judged 53.3** — so a structural-only gate cannot exclude the one
failure mode a buyer is actually protecting against.

`min_judged_efficacy` gates the LLM-as-judge score (`aiqg.model_quality.
efficacy_judged`, 0-100, rescaled from the judge's native 0-1). It is stored and
gated **beside** the structural score rather than blended into it, because the
two carry very different coverage — judged runs 16-22%, the judge sample rate
net of abstains, against 81-100% structural. Blending forces a choice between a
weighting that is defensible and one that works:

| weighting | that 100 / 53.3 cell becomes | consequence |
|---|---|---|
| coverage-weighted | **91.3** | the judged 53.3 is laundered; the gate cannot see it |
| equal-weight | 76.7 | asserts 3 judged samples weigh as much as 13 structural |

Two floors, each read at its own coverage, avoids the choice entirely.

**The judged floor tests its own evidence.** `judged_samples` is counted
separately from `samples`, and `min_samples` applies to each independently. The
two diverge hard — a cell routinely holds 1,145 structural samples and zero
judged ones — so a judged floor reading `samples` would gate on a measurement
nobody took. With no judged evidence the gate abstains and records that it did,
so a candidate that passed because nobody could judge it stays distinguishable
from one that passed on its merits.

**Self-graded scores are excluded** from `efficacy_judged`. The gate decides
which candidates are eligible to be routed, so a model grading its own output
would be voting on its own eligibility. The rows are still stored and still
surface on dashboards; they are dropped only from the aggregate the router
reads. Rows that name no grader at all are treated as self-graded — unknown must
not read as independent.

### 5.9 Cache keys — three caches, three keys

> **Detailed specification:** [[cache-keys-and-sessions]] covers key construction,
> normalisation rules, the epoch model, storage, edge cases and a test plan.

| cache | key today | TTL | store |
|---|---|---|---|
| C1 exact | sha256(tenant, vendor, model, messages, temperature, seed…) | 10m | `redis-shared` |
| C4 semantic | embedding(`lastUserText`) + scope(tenant, model, scoring_version) | 30m | `redis-semcache` |
| vendor prompt cache | not ours — the vendor hashes our prefix bytes | 5m / 1h | vendor |

Six rules, of which two carry the weight:

- **Cross-model reuse is an opt-in second lookup, not a key change.** Dropping
  `model` from the key silently serves an Opus answer to a Haiku request,
  corrupting attribution and making CLEAR scores incomparable. If wanted, it is a
  separate lookup stamped `cache_state=cross_model_hit`.
- **Reduction must be deterministic**, or it fragments C1 *and* the vendor prefix
  at once. Currently true — reduction is query-anchored — but the invariant is
  implicit and load-bearing for two caches, so it should be stated and tested.

The rest: normalise before hashing (key order, whitespace, string-vs-array
content fragment silently); exclude routing-only fields so retries are not
misses; key the prefix on the **stable span only**, never the trailing user turn.

---

## 6. The contract

```jsonc
// POST /internal/policy/resolve → 200
{
  // ---- existing, unchanged ----
  "bundle_id":   "6da56444-…",
  "bundle_name": "Compliance",
  "source":      "route_rule",       // explicit | route_rule | tenant_active | default
  "reduction":   { /* extraction policy */ },

  // ---- new, all optional; absent = today's behaviour ----
  "target":      { "provider":"anthropic", "model":null, "source":"route_rule" },
  "selection":   { "strategy":"expected_cost", "weights":null },
  "switching":   { "min_improvement_pct":25, "dwell":"60s", "warm_cache_bias_pct":15 },
  "fallback":    { "chain":[{"provider":"anthropic","model":"claude-haiku-4-5-20251001"},
                            {"provider":"openai","model":"gpt-4o-mini"}],
                   "on":["vendor_error","timeout","context_overflow"] },
  "affinity":    { "key_source":"conversation", "scope":"vendor+model",
                   "ttl":"5m", "on_break":"prefer_same" },
  "health":      { "eject_after":{"consecutive_errors":5}, "ejection_window":"30s",
                   "half_open_after":"60s", "treat_429_as":"backoff" },
  "budgets":     { "retry_ratio_pct":20, "max_attempts":2, "hedge_after_ms":null },
  "signals":     { "min_efficacy":70, "max_assurance_severity":"medium",
                   "min_samples":200, "max_staleness":"24h",
                   "exclude_synthetic":true, "on_insufficient_data":"ignore" },
  "limits":      { "max_context_window":200000, "max_output_tokens":4096 },
  "constraints": { "deny_vendors":["…"], "require_zdr":false },
  "cache":       { "cross_model_reuse":false },
  "enforcement": { "mode":"observe" }   // Stage 4.1; absent = observe-only
}
```

### 6.1 Validation

1. `target.provider` must name a configured, enabled provider for the tenant.
2. Every `fallback.chain` entry must be a valid `(provider, model)` pair and
   satisfy `constraints` — rejected at write time.
3. A chain may not begin with the target (that is a retry) or repeat an entry.
4. `limits.max_context_window` may only **lower** a provider's advertised window;
   raising it turns a clean pre-flight rejection into a vendor error.
5. `affinity.ttl` may not exceed the vendor's cache lifetime.
6. `budgets.hedge_after_ms` requires `max_attempts ≥ 2`, and is rejected when
   `affinity.scope` is set — a hedge to another vendor is a guaranteed cache miss.
7. `selection.strategy = expected_cost` requires a verbosity factor above the
   sample floor; below it, fall back to the `max_tokens` estimate and say so on
   the event.
8. `switching.min_improvement_pct` may not be 0 while `affinity` is set.
9. `cache.cross_model_reuse = true` requires the tenant to acknowledge that CLEAR
   scores become incomparable across reused entries.
10. `enforcement.mode = enforce` requires at least one bundle rule with a
    non-`log` action, so "enforcing" never silently means "doing nothing".

---

## 7. Implementation plan

Nine steps, each independently shippable and additive. Every step lists work in
all three repositories plus the UI, because several of these features are
unusable without an editor — a fallback chain nobody can author is not a feature.

**Cross-cutting UI decision.** `RoutingManager` today is a table with an inline
create row, adequate for *matcher → bundle*. Steps 1–6 add six more concerns
(target, resilience, fallback, affinity, selection, signals). A single inline row
cannot carry that. **Recommendation: keep the table as the list view and add a
full-height drawer editor with sections**, introduced at step 1 and extended
thereafter, so each step adds a section rather than redesigning the surface.

---

### Step 0 — Unify the matcher

| Repo | Work |
|---|---|
| **aether-shared** | New shared Go module `go-aiqg-matcher`: matcher struct, strict parse, evaluate, canonicalise. Single source of truth. |
| **aiqg-dashboard-be** | Replace `internal/handlers/route_match.go` with the shared library; keep write-time validation. One-shot idempotent migration rewriting 9 stored cohorts (`url_path` substring → `regexp.QuoteMeta`). |
| **tas-llm-router** | Replace the cohort matcher in `pkg/aiqg/experiments` with the shared library. |
| **aiqg-ui** | Extract `MatcherEditor` from `RoutingManager`; reuse it in the Experiments cohort editor so both surfaces offer the same fields and validation. Add inline regex validation and a **“test matcher”** affordance that shows which recent requests a matcher would select. |

**Acceptance** — one evaluator; 9 cohorts rewritten; second implementation
deleted; a replayed traffic sample selects identically pre/post.

**Risk** — the migration is one-way. Mitigated by 0 running experiments and a
pre-migration export.

---

### Step 1 — `target` end to end

| Repo | Work |
|---|---|
| **aiqg-dashboard-be** | `bundleResolveResponse` returns `target` from `route_rule.provider_override`; record which rung set it. |
| **tas-llm-router** | Read `target`; pin provider/model before selection; stamp `target_source` on the event. |
| **Data** | Two event fields → Timescale columns. |
| **aiqg-ui** | **New drawer editor** (see above), section 1 *Matcher*, section 2 *Route to* — provider select, optional model, and an explicit “no override” state. `matcherSummary` gains the target. Live Monitor and Traffic Explorer show which rung chose the provider. |

**Acceptance** — a live request carries `source=route_rule` **and** lands on the
rule’s provider. **Gate:** this must be demonstrated on live traffic before
step 2 (§10).

---

### Step 2 — `health` + `budgets`

| Repo | Work |
|---|---|
| **tas-llm-router** | Per-target circuit state in Redis so replicas share it; ejection on consecutive errors or error-rate; half-open single-probe restore; retry budget accounted as a ratio of live requests; `429` → backoff honouring `retry-after`, no ejection. |
| **aiqg-dashboard-be** | `health` + `budgets` in resolve; CRUD and validation on the route rule. |
| **aiqg-ui** | Drawer section 3 *Resilience*: eject-after, window, half-open delay, 429 policy, retry ratio, max attempts — each with a plain-language explanation of the failure it prevents. **New Provider Health panel on Live Monitor**: per-provider state (healthy / ejected / half-open), last transition, and reason. Operationally this is the most important new surface in the whole plan — an ejection nobody can see is indistinguishable from an outage. |

**Acceptance** — induced 5xx ejects within the window and restores half-open; a
429 backs off without ejection; retries never exceed the ratio under load.

---

### Step 3 — `fallback.chain` + `constraints`

| Repo | Work |
|---|---|
| **aiqg-dashboard-be** | `chain` JSONB on route rule; tenant-level `constraints`; write-time validation of every chain entry against constraints and the provider catalogue. |
| **tas-llm-router** | Walk the chain on eligible failures only; stamp chain position and the reason it advanced. |
| **aiqg-ui** | Drawer section 4 *Fallback*: ordered chain builder — add, remove, drag-reorder, provider+model pickers, inline validation showing *why* an entry is rejected. Tenant **Constraints editor** (deny vendors, require zero-retention) in Governance. Errors page gains a fallback breakdown: how often, to what, and why. |

**Acceptance** — the chain walks in order on induced failure; a denied vendor is
rejected at write time, not discovered at failover.

---

### Step 4 — `affinity` + `epoch` + cache-control pass-through

| Repo | Work |
|---|---|
| **tas-llm-router** | Affinity store in Redis keyed `(tenant, conversation, epoch)` → provider/model; epoch from `cachePrefixHash` + idle bucket; **pass client `cache_control` through** (closes #100). |
| **aiqg-dashboard-be** | `affinity` in resolve. |
| **aiqg-ui** | Drawer section 5 *Affinity*: key source, scope, TTL, on-break behaviour. Caching settings page gains a **Provider affinity** card. Traffic Explorer shows, per request, whether affinity held, and when an epoch incremented and why (prefix change vs idle expiry). |

**Acceptance** — vendor cache-read share measurably rises on a repeated-prefix
flow; epoch increments on prefix change and on idle beyond TTL.

---

### Step 5 — `selection` + `switching`

| Repo | Work |
|---|---|
| **aiqg-dashboard-be** | Scheduled job building the verbosity table per `(model, workflow)` from events, with sample floor, decay window and staleness marking; served on resolve. |
| **tas-llm-router** | `expected_cost` strategy; `weighted` for canary; hysteresis — minimum improvement, dwell timer, warm-cache handicap. |
| **aiqg-ui** | Drawer section 6 *Selection*: strategy picker with an explanation of each, weights editor for canary, switching thresholds. **New “Model economics” report** — measured verbosity per model × workflow, cost per request, and the verbosity budget against actual, so the routing decision is legible rather than a black box. Staleness and low-sample states shown explicitly. |

**Acceptance** — expected-cost differs from list-price ranking on a known case;
no flapping under a synthetic price oscillation; abstention below the sample
floor is visible in the UI.

---

### Step 6 — `signals` (CLEAR-gated routing)

| Repo | Work |
|---|---|
| **Prerequisite** | Demo-flow / synthetic attribution stamped on events, so test traffic can be excluded. |
| **aiqg-dashboard-be** | Aggregate CLEAR per `(model, workflow, tenant)` excluding synthetic; staleness; serve as `signals`. |
| **tas-llm-router** | Filter the candidate set by floors *before* selection; stamp which candidates were filtered and on which dimension. |
| **aiqg-ui** | Drawer section 7 *Quality gates*: minimum efficacy, maximum assurance severity, sample floor, staleness, behaviour on insufficient data. **CLEAR Scorecard gains a “routing eligibility” view** — which models currently pass or fail this tenant’s floors, on what evidence, with sample counts. Traffic Explorer shows “candidate excluded by signals” as a first-class outcome. |

**Acceptance** — the assurance gate drops a candidate on evidence; synthetic
traffic is excluded from aggregates; thin data is a no-op.

---

### Step 7 — `limits`

Depends on the model registry (tas-llm-router #2–#6).

**UI** — registry admin view: models with status (active / deprecated /
unavailable), context windows, pricing and last sync; per-route limit overrides
that may only lower a provider’s advertised window.

---

### Step 8 — `enforcement` (Stage 4.1)

| Repo | Work |
|---|---|
| **tas-llm-router** | Apply rule actions at decision points B and C; fail-open/closed per configuration; stamp the enforcement outcome and the mode that applied. |
| **aiqg-dashboard-be** | `enforcement.mode` in resolve; validation that an enforcing bundle has at least one non-`log` rule. |
| **aiqg-ui** | **Enforcement toggle per bundle with a dry-run diff** — *“if this bundle had been enforcing over the last 7 days, N requests would have been blocked and M redacted; here they are.”* This is the single most important UI in the plan: it converts enforcement from an act of faith into a reviewable decision. Rule editor shows per-rule impact counts. Security report separates *would-block* from *blocked*. |

**Acceptance** — a `block` rule blocks; an enforcing bundle containing only `log`
rules is rejected; the dry-run diff matches actual enforcement when enabled.

#### Step 8, as built (2026-12-29)

A rule's action is one of `log`, `redact`, `tokenize`, `block` (`aiqg.policy_rule.action`;
`tokenize` added by aiqg-dashboard-be migration 091). Actions apply to the **request** only,
and only when the resolved bundle's `enforcement.mode` is `enforce`. In `observe` the gateway
records `would_block` / `would_redact` and changes nothing.

| action | In an enforcing bundle | Event outcome |
|---|---|---|
| `log` | Nothing. The finding is recorded. | `allowed` |
| `redact` | The values that rule matched are masked before the vendor call. Only those: a pattern the bundle logs, or has no rule for, is left as it was. | `redacted` |
| `tokenize` | The values that rule matched are replaced by a token before the vendor call, and the token is turned back into the value in the response written to the caller. | `redacted` |
| `block` | The request is refused with HTTP 422, `blocked by policy: <pattern ids>`. Never the matched value. | `blocked` |

- **Strongest wins.** A request matching a `block` rule and a `redact` or `tokenize` rule is blocked.
- **Redaction is per rule.** It works from the findings the inbound scan produced, with no second scan. The gateway-wide `GATEKEEPER_REDACT_ENABLED` switch is separate: it masks every finding regardless of the bundle and is unchanged.
- **Redaction fails closed.** If a governed value cannot be replaced, the request is refused with 422.
- **Tokens** are `[kind:tk<16 hex>]`, a keyed hash (HMAC-SHA256, `AIQG_TOKENIZE_KEY`) of tenant and value. They are deterministic, so the same value is the same token on every request and replica and prompt caching keeps working, and they are never shared between tenants.
- **Where the value comes back.** Only in the caller's copy of the response: buffered, cached and streamed (a token split across stream deltas is held until whole). The stream buffer, the response cache, the judge, events and the content topic keep the token.
- **The vault.** With `AIQG_TOKENIZE_VAULT_URL` set, token → value is written to Databunker before the token is used (one record per token, found by `login = <tenant>.<token id>`). Without it, a token is reversible for that request's caller only. No API reads the vault yet. Manifests and setup: `k8s-shared-infrastructure/databunker.yaml` and `DATABUNKER-SETUP.md`.
- **Never raw.** With no key, or when the vault does not take a value, a `tokenize` match is masked like a `redact` match. `llm_router_tokenized_values_total{outcome}` counts `tokenized` against `masked`.
- **Not built:** tokenization has no outcome of its own on the event (it shares `redacted`); responses are not scanned against bundle rules; the mask format is the gateway-wide `GATEKEEPER_REDACT_STRATEGY`, not per rule.

---

### Step 9 — AIR Ops suggestion stage

| Repo | Work |
|---|---|
| **aiqg-dashboard-be** | Suggestion engine evaluating computable conditions over existing configuration and events; suggestion store with evidence and provenance. |
| **aiqg-ui** | **New “Recommendations” surface** — an inbox of suggestions, each showing the condition, the evidence, and the affected traffic. Accepting records a decision and names the review that precedes the change; AI-generated explanations render as drafts with provenance shown. Nothing applies without review. |

**Acceptance** — a detected condition produces a suggestion carrying its
evidence; accepting one leads to the dry run for that change; no suggestion can
activate a change without human approval.

#### The conditions (§10.4 was never written — these replace the forward reference)

The plan referred to "policy classes per §10.4", but §10.4 does not exist. Rather
than invent a taxonomy, the conditions below were chosen by measuring which ones
could produce a defensible verdict against real data on 2026-08-22.

| Condition | Fires when | Data it needs | Status on that date |
|---|---|---|---|
| `findings_not_acted_on` | A bundle in `observe` has enabled block/redact rules, and ≥5 findings matched *those* rules in the window | Bundles, rules, scan findings | **Fires** — HIPAA, 48 governed findings over 30 days |
| `pin_without_fallback` | An enabled route rule sets `provider_override` with no fallback chain | Route rules only | Configuration-only; fires whenever the shape exists |
| `cheaper_model_available` | Two or more model/workflow pairs clear the verbosity sample floor and one is cheaper | `aiqg.model_verbosity` | **Abstains** — 0 of 2 pairs clear the floor of 100 |

**`cheaper_model_available` rebuilt with a dollar value (Plan #23 B5, aiqg-dashboard-be#390).** It now reads the Lab's live evidence (`ModelSelectionStore.Cells`/`Judged`, so simulated and synthetic traffic never count) and the gateway price list. Within one workflow it compares the model with the most live requests against every other model that served the same work in the last 7 days, and fires only when both have ≥ 100 measured answers, ≥ 200 scored answers and ≥ 200 **judged** answers (the Lab's live minimums) and a price on the list (unpriced is never $0); the candidate must be cheaper per request, judged quality within 0.05 (the experiment verdict's non-inferiority margin), and finished-cleanly not significantly worse (the Lab's two-proportion test). Efficacy alone is not enough: on 2026-12-10 it rated a free 0.5B model as no worse than gpt-4.1-mini on EV Motors' agentic work while the judge scored it 3/100. On that date it abstains for every tenant (most judged answers for any model and workflow: 104).

The value, stored in `evidence.value`:

```
usd_per_week  = requests_per_week × (incumbent − candidate) cost per request
usd_per_month = usd_per_week × 52 / 12
cost per request = incumbent's mean input tokens × model's input price
                 + model's OWN mean output tokens × model's output price
```

`evidence.value.basis` holds every input (requests in window and per week, each side's samples, token means, prices and cost per request, the delta), the window, the minimums, the exclusions and the price-list version. Every suggestion in the API now carries `value`: `{status: "estimated", usd_per_month, usd_per_week, summary, basis}` read verbatim from evidence, or `{status: "none", reason}`. A figure without its basis is never served, and nothing is computed on read.

Three design points that came out of building it:

**Abstention is a reported outcome, not silence.** Every condition returns
`fired`, `clear`, or `insufficient_evidence`, and the last is rendered with what
it would need. A suggestion engine that quietly skipped the cost check would look
identical to one that ran it and found nothing to save — and an operator would
reasonably conclude their routing was already optimal. The measurement above is
the reason this is not hypothetical: on the day it shipped, the majority of
conditions could not run.

**Only governed findings count.** `findings_not_acted_on` counts findings for
patterns the bundle has an *acting* rule for. HIPAA's tenant produced 36
`aiqg-bloated-context` findings in the window, all governed by `log` rules;
counting them would have advertised 84 findings where enforcing would touch 48.
Overstated evidence is how an inbox loses its reader.

**Synthetic traffic is excluded from the count.** Our own probes would otherwise
argue for enforcing against themselves — the same class of error as the
`gpt-4o-mini` probe pollution recorded in `routing-measurements.md`.

**Why the engine holds no failure of its own.** One broken condition is isolated
into `errored` and reported separately from `abstained`: "we could not look" and
"looking broke" call for different responses, one a data problem and the other a
defect. An inbox that empties because a single query regressed is worse than one
that shows what it could and says what it could not.

**Why there is no apply endpoint.** Accepting a suggestion sets its status and
returns the next step in words. A test asserts the route does not exist, so
adding one is a deliberate act someone has to justify against the acceptance
criterion above.

---

### Sequencing rationale

- **Health before chains** — a chain without cooldown fails faster in a loop.
- **`switching` with `selection`** — an expected-cost router without hysteresis is
  the flapping cost machine of §3.3.
- **Synthetic attribution before signals** — scoring a vendor on our own test
  harness is worse than not scoring it.
- **Enforcement late** — it is the only step that changes a customer-visible
  outcome, and its dry-run diff depends on measurement already being trusted.
- **Suggestions last** — a suggestion engine is only as good as the signals
  beneath it.

### UI work summary

| Surface | Change | Step |
|---|---|---|
| `MatcherEditor` (new, shared) | extracted, reused by routing + experiments | 0 |
| Route rule **drawer editor** (new) | 7 sections added progressively | 1–6 |
| Live Monitor | **Provider Health panel** | 2 |
| Governance | tenant **Constraints editor** | 3 |
| Errors report | fallback breakdown | 3 |
| Caching settings | provider affinity card | 4 |
| Traffic Explorer | affinity state, epoch changes, signal exclusions | 4, 6 |
| Reports | **Model economics** (new) | 5 |
| CLEAR Scorecard | **routing eligibility** view | 6 |
| Registry admin (new) | models, status, windows, pricing | 7 |
| Policies | **enforcement dry-run diff** | 8 |
| **Recommendations** (new) | suggestion inbox → experiment or policy draft | 9 |

## 8. Decisions taken

| decision | date | rationale |
|---|---|---|
| Composite CLEAR is **not** a routing input | 2026-08-19 | Weights are a presentation choice; coverage varies 60–100% by model; equal weighting trades a dollar against a quality point |
| Matcher unification is a **rewrite**, not dual-write | 2026-08-19 | 0 of 9 experiments running; the window closes when experiments carry real traffic |
| RE2 regex over substring | 2026-08-19 | Substring cannot express anchoring; regex can express substring |
| Hedging **off** by default | 2026-08-19 | Doubles cost, guarantees a cache miss |
| 429 is **backoff**, not unhealthy | 2026-08-19 | A throttled provider is healthy; `retry-after` says when |
| Experiments may override **`model` only** | 2026-08-19 | A test must not relax a compliance policy |

---

## 9. Open questions

1. **Does an experiment's model swap survive a fallback?** A fallback that leaves
   the experiment also breaks affinity, so the answer is probably "leave, and
   record both".
2. **Is `provider_override` a hard pin or a preference?** Suggested: a pin, with
   `fallback.chain` the only sanctioned escape — configuration rather than policy.
3. **Whose affinity key wins** when a tenant sets `key_source: conversation` and
   the caller supplies `prompt_cache_key`? Proposed: the caller's.
4. **Does `time_window` belong in this pass**, while the matcher is open?
5. **Is `workflow_type`'s doc wrong, or its code?** The design says MVP must
   reject it; the implementation matches on it.
6. **Where does the verbosity table live** — dashboard-be (gateway stays
   stateless) or the gateway (fresher, but two services disagree about price)?
7. **Does `switching.dwell` apply across a fallback?** A failover is not a price
   decision, so probably not — otherwise an outage pins you to a degraded provider.

---

## 10. Risks

- **Route-rule matching is barely exercised** — one tenant, one match-all rule,
  proven via a direct resolver call. Gated at step 2.
- **Enforcement raises the cost of a matcher bug** from invisible to
  account-wide. Strict decoding and write-time validation (aiqg-dashboard-be
  #123) are prerequisites.
- **Affinity and cost-optimisation are in genuine tension.** The contract makes
  the trade explicit rather than choosing globally — but a tenant can configure a
  combination worse than either alone, and the UI must say so.
- **Expected-cost routing optimises for brevity if unguarded** — a terser model
  may simply be answering less.
- **Verbosity is workload-specific and drifts.** A factor measured on
  `single_turn_qa` says nothing about `rag`, and a prompt change moves it
  overnight. Needs a decay window and a staleness alarm.
- **Routing on CLEAR creates a one-way door unless exploration is explicit.** A
  model routed away from stops being measured and can never recover. The
  experiment runner must be the designated explorer, and its traffic excluded
  from the aggregates it feeds.
- **This adds surface to a component that is already three systems.** Mitigated
  by every field being optional; the residual risk is that "optional" becomes
  "undocumented default nobody understands".

---

## Appendix A — Prior art

Surveyed 2026-08-19: single-pass web research against primary docs. **Not**
3-vote verified to the standard of `AIQG_COMPETITIVE_LANDSCAPE.md`.

| product | selection | failure handling | affinity |
|---|---|---|---|
| **LiteLLM** | shuffle, least-busy, usage, latency, cost — per model group | per-deployment **cooldown**; in-group weighted failover, then cross-group `fallbacks`; `order` tiers | — |
| **Portkey** | weighted `loadbalance`; `conditional` on metadata | fallback, retries, circuit breakers, timeouts | — |
| **OpenRouter** | sort by price/throughput/latency; inverse-square price weighting | deprioritises a provider with an outage in the last 30s | — |
| **Kong AI Gateway** | provider + semantic routing | gateway retry/breaker | — |
| **Cloudflare AI Gateway** | weighted LB | fallback across providers *and API keys* | — |
| **Envoy AI Gateway** | prioritised `backendRefs` | primary → next healthy fallback | — |
| **Bifrost** | priority list | per-provider retry budget, then next in chain | — |
| **Vercel AI Gateway** | per-request provider priority list | retries + fallback | — |
| **llm-d / vLLM stack** | scores replicas by **prefix-match length** vs load | k8s health | **prefix-cache-aware** |
| **RouteLLM / Not Diamond / Martian** | learned router on *predicted* quality per query | escalation cascade | — |

Four convergences we lack: per-target cooldown, ordered failover tiers,
token-based rate limiting, and compliance as a routing input.

## Appendix B — The load-balancer canon

| mechanism | applies? |
|---|---|
| Passive health / outlier detection | ✅ directly — the missing cooldown |
| Circuit breaking, retry budgets | ✅ especially the retry cap; this storm is billed |
| Priority levels / locality failover | ✅ the fallback chain, properly modelled |
| P2C + Peak EWMA | ✅ routes on observed, not configured, performance |
| Ring hash / Maglev | ✅ the affinity primitive |
| Slow start | ↻ reinterpreted: a cold *prompt cache* |
| Connection draining | ↻ reinterpreted: *conversation* draining |
| Active health checks | ~ weak — says nothing about *your* key being throttled |
| Session persistence | ✅ but for entirely different reasons (§5.5) |

**Where the analogy breaks:** the unit of work is not a connection (32 vs 3,324
input tokens); **429 is not 5xx**; failure is slow *and billed*, which raises the
value of retry budgets; and targets are stateful in a way HTTP backends are
deliberately not.

## Appendix C — Measurements and method

All figures from our own systems on 2026-08-18/19.

| figure | source |
|---|---|
| Token profiles, verbosity by model | `aiqg.event_metrics` by model/workflow, `token_accounting` |
| CLEAR coverage and means | `aiqg.event_metrics` → `clear_scores`, n = 2,042 scored events |
| Cache write/read multipliers | Anthropic prompt-caching pricing (1.25× write, 0.10× read) |
| Prefix size 3,324 tokens | measured mean input for the `rag` workflow |
| Experiment estate (9 / 18 / 0) | `aiqg.experiment`, `aiqg.experiment_variant` |
| Prompt-cache routing gains | published benchmarks on self-hosted vLLM replicas (external) |

**Known contamination:** efficacy figures include this session's verification
traffic, which truncated at `max_tokens` 5 and 64 and therefore scored 60. Any
production use of efficacy must exclude synthetic traffic first.

## Appendix D — Related documentation

- [[cache-keys-and-sessions]] — key construction and session identity in detail
- [[route-rule]] · [[policy-bundle]] · [[policy-rule]] · [[experiment]] · [[extraction-policy]]
- `tas-llm-router` #2–#6 (model registry) · #100 (`cache_control` dropped)
- `AIQG_COMPETITIVE_LANDSCAPE.md` — scoring and inline-security competitive set
- `AIQG_ROUTING_COMPETITIVE.md` — routing-specific competitive analysis
- `AIQG_ROUTING_CAPABILITIES.md` — outward-facing capability overview
