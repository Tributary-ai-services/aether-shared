# Routing rewrite — decision log

**Status:** living record · **Covers:** steps 0–6 · **First written:** 2026-08-21
**Companions:** [`routing-decision.md`](./routing-decision.md) (the design) ·
[`routing-measurements.md`](./routing-measurements.md) (the evidence)

Decisions taken while building the routing rewrite, each with the reasoning and
**what would change it**. That last column is the point: a decision recorded
without its reversal condition is documentation, not a decision anyone can
review. Where a decision was made under a constraint that has since moved, say
so and revisit.

Several of these were close calls. They are marked ⚖️.

---

## 1. Failure taxonomy

### 1.1 Eject-eligibility and fallback-eligibility are separate axes

**Decision.** Two independent classifications of the same error, sharing no
type: `breaker.ClassifyError` (should this count against the provider?) and
`breaker.ClassifyFailure` (would a different provider do better?).

**Why.** They disagree constantly, and both disagreements matter:

| failure | ejects? | falls back? |
|---|---|---|
| 5xx / timeout | yes | yes |
| 429 rate limit | **no** — vendor is healthy, throttling | **yes** — another has capacity |
| context overflow | **no** — our request was too big | **yes** — a bigger window serves it |
| malformed / bad key | no | **no** — every provider rejects identically |

The context-overflow row is what a naive "4xx means don't try elsewhere" rule
gets exactly backwards. The malformed row matters because advancing there
multiplies one client error across every vendor and buries the real cause.

**What would change it.** A third consumer needing a different cut of the same
errors — at which point the taxonomy probably wants to be data rather than two
functions.

### 1.2 ⚖️ Breaker proceeds with nowhere to go; constraints fail

**Decision.** When a target is ejected and no alternative exists, the request
**proceeds**. When every provider is denied by constraints, the request
**fails**.

**Why.** Deliberately opposite postures for a similarly-shaped situation. An
ejection says *this target looks broken* — it may have recovered, and refusing
every request is worse than trying. A constraint says *this vendor must never be
used* — serving anyway is the breach the constraint exists to prevent.

**What would change it.** If ejections start being trusted enough that
proceeding is usually wrong, this is the first thing to flip. Watch for
ejected-and-proceeded requests that then fail anyway.

---

## 2. Pins, chains and precedence

### 2.1 ⚖️ `provider_override` is a pin, with the chain as its only escape

**Decision.** Settles open question 2. An unusable pin enters the fallback chain
at tier 1 rather than reverting to the configured strategy.

**Residue, deliberate.** With **no** chain configured, an unusable pin still
falls through to the strategy. Failing outright would turn a provider blip into
a tenant outage for every rule that has not adopted a feature that shipped
minutes earlier. The escape is recorded on the decision either way.

**A tier's model travels with its provider (AIQG-149, 2026-12-13).** Entering
the chain sends the tier's `model`, not the caller's. Every other path that
moves a request to a different provider *without* a model of its own — the
breaker's reselection, a constraint replacing a denied vendor, affinity, and
the caller's `fallback_config` — moves it only to a provider that serves the
request's model, and otherwise does not move it. Before this, the escape sent
the caller's model to the tier's provider, which 404'd while the routing reason
claimed the request had moved. A failure on the tier entered this way resumes
the chain at the *next* tier.

**Every strategy chooses only among providers that serve the model (2026-12-13, tas-llm-router 5.132.0).**
Cost, performance, round-robin, a rule's `weighted` and `expected_cost`
selection, and the router-built fallback list all start from the healthy
providers that *serve* the request's model; before this, cost and round-robin
ranked every healthy provider and could choose one that 404s on the model.
"Serves" is read from the provider's capability card (its configured `models:`
list), the same card `GET /v1/models` renders, so the catalogue and the routing
cannot disagree. A model also matches a listed entry when it is that entry's
**dated snapshot** (`-YYYYMMDD` or `-YYYY-MM-DD`, e.g. `gpt-4o-mini-2024-07-18`
→ `gpt-4o-mini`); nothing looser — no `-latest`, no case folding, and an
undated id never matches a dated listing. Registry aliases (`registry.enabled`,
default off) are resolved before selection. A provider with **no** model list
still counts as serving everything (the #151 posture for pins).
`routing_reason` gains `not considered (do not serve <m>): <providers>`.
When no provider can take the model the request fails with a stated reason:
**404** `model <m> is not served by any configured provider` when none is
configured for it (what `GET /v1/models/{m}` and the vendors answer for an
unknown model; a retry cannot help), and **503** when the providers that serve it
are unavailable (unhealthy, breaker open, not permitted), the status every
"no healthy provider" failure already had. A pin that does not serve the model
still escapes to the chain or the strategy as above, never to a non-serving
provider. Measured before shipping: across the 7 days to 2026-12-13, all 6,266
live (non-probe) `event_metrics` rows asked for a model their serving provider
lists, and 100% of routed requests already took the `specific` strategy, so no
tenant's routing changed.

**A customer's per-request key stays with the provider it was sent for.** When
routing moves a request off the provider it was aimed at (an unusable pin, a
denied vendor, an open breaker, affinity), a `TAS-Upstream-Authorization` key
is bound to that original provider, and the provider actually called gets its
own key decision (stored key → shared key if allowed → 402 for BYOK-only),
exactly as a fallback provider does (tas-llm-router#291).

**What would change it.** Chains becoming the norm. Once most rules carry one,
this branch should narrow to an error. **Review when: >80% of rules with a
provider_override also have a chain.**

### 2.2 Affinity is last in precedence

**Decision.** `constraints → health → pin → affinity`.

**Why.** Affinity is an *economic* optimisation. A warm cache on a denied vendor
is a compliance breach; on an ejected provider it is worthless; and an operator
naming a provider outranks an inferred preference. The usable predicate runs
**before** a stored target is offered, so a bad provider is never proposed
rather than filtered afterwards.

**What would change it.** Nothing foreseeable. If this ordering is ever
inverted, the economics have been allowed to outrank correctness.

---

## 3. Scoping

### 3.1 Constraints are tenant-scoped; affinity is rule-scoped

**Decision.** Deliberately inverse.

**Why.** Constraints describe the **customer's obligations** — per-rule they
would be one forgotten rule away from being violated. Affinity describes a
**traffic pattern** — multi-turn agent flows want it, single-shot classification
traffic has no conversation to stick to.

**What would change it.** A tenant needing different compliance boundaries per
workload — real in principle (different data classifications through one
gateway), and it would make constraints a two-level thing rather than moving
them.

### 3.2 A rule's config REPLACES the gateway's, it does not merge

**Decision.** For affinity and prompt-cache mode.

**Why.** A merge makes "this rule turns the feature **off**" inexpressible — an
empty `key_source` would read as "inherit" and silently leave affinity on, the
opposite of what an operator writing an empty block means.

**What would change it.** If partial overrides become the common case, the fix
is an explicit `"inherit"` sentinel rather than switching to merge semantics.

---

## 4. Measurement

### 4.1 dashboard-be measures tokens; the gateway applies prices

**Decision.** Settles open question 6.

**Why.** The gateway cannot query Timescale on the hot path, and must not: a
routing decision that depends on an analytics database is one that fails when
analytics does. Splitting it this way means only **one** service knows prices —
the one computing cost — so there is nothing to disagree about.

**What would change it.** Prices becoming per-tenant (BYOK negotiated rates),
which would put pricing in the control plane and invert this.

### 4.2 Abstention is first-class and must be reported

**Decision.** Below the sample floor, `expected_cost` prices at `max_tokens` as
before **and records that it abstained**. Quality gates likewise report
abstained rather than passed.

**Why.** A router that silently reverts to the behaviour it was meant to
replace, while an operator believes the new one is running, is worse than one
that never shipped — nobody has a reason to look. "We abstained" and "we
measured and this is what we got" are different facts.

**What would change it.** Nothing. This is the load-bearing honesty property of
the whole measurement layer.

### 4.3 ⚖️ Sample floors are high enough to exclude everything today

**Decision.** Verbosity floor 100, signals floor 200. On current volume,
essentially nothing clears either.

**Why.** Routing money or excluding models on a handful of requests is how a
measurement-driven router becomes worse than the guess it replaced.

**What would change it.** Traffic volume. **Review when: any (model, workflow)
pair sustains >500 real requests in the measurement window** — at that point the
floors are doing real work rather than being a blanket no-op, and are worth
tuning per tenant.

### 4.4 ⚖️ The verbosity window is 7 days, which currently yields nothing

**Decision.** 7-day default, configurable. 30 days would produce one usable
cell; 7 produces none.

**Why.** Freshness — a model's behaviour change should surface rather than be
averaged away by a month of history. Widening it to make the table look
populated would be optimising the appearance of the feature.

**What would change it.** Evidence that model behaviour is stable over a month,
or a tenant with enough volume that 7 days clears the floor.

---

## 5. Synthetic traffic

### 5.1 Mark-at-source, with a denylist as interim

**Decision.** `TAS-Synthetic` is the mechanism; the source-app denylist covers
rows written before it existed. The event records **which fired**.

**Why.** Marking is exact and survives renaming; a denylist is a heuristic that
will rot. Recording which mechanism caught each event is what lets the
denylist's contribution be watched.

**What would change it.** **Review when: the denylist's share of synthetic
classifications is near zero** — then delete it. **If it is still growing a year
from now, mark-at-source was never adopted** and the reason needs finding.

### 5.2 Synthetic exclusion is on by default everywhere

**Decision.** For verbosity *and* quality aggregates.

**Why.** Measured: our probes made a model look ~16× cheaper **and** scored it
100 on efficacy and assurance. The biases point the **same way**, so they
compound rather than cancel — an unguarded router would send everything to
whatever we test with most.

**What would change it.** Nothing. A tenant may switch it off per rule, which is
their call to make explicitly.

---

## 6. Selection

### 6.1 Hysteresis ships with `expected_cost`, not after it

**Decision.** Same commit.

**Why.** An expected-cost router without hysteresis flaps, and flapping pays the
prompt-cache re-warm twice. At a measured 3,324-token RAG prefix a 5% saving
needs 126 further requests to repay one write. Shipping the strategy alone would
be shipping precisely the machine the design warns about.

**What would change it.** Nothing.

### 6.2 The warm-cache handicap, not just a threshold

**Decision.** The required improvement **rises** when a switch would discard a
warm cache, and the refusal reason says so.

**Why.** "Must be 25% better" is a number someone picked. "Must beat the
alternative plus the cache you are about to throw away" is the actual economics.
Naming it matters — someone who set 25%, sees 30%, and watches it refused would
otherwise conclude the router is broken.

**What would change it.** Measuring the re-warm cost directly per request, which
would replace the percentage with a real figure.

### 6.3 Weighted selection is deterministic, not random

**Decision.** Hash a stability key; sort providers before allocating bands.

**Why.** A 90/10 split that reshuffles every turn gives every conversation a 10%
chance of a cold cache on **every request**, instead of 10% of conversations
running on the canary. Sorting matters because Go randomises map iteration —
without it the same config reassigns its cohort on every process start.

**What would change it.** Nothing.

---

## 7. Quality gates

### 7.1 Floors and gates, never an optimisation target

**Decision.** CLEAR dimensions filter the candidate set **before** selection;
cost chooses among survivors. Lexicographic.

**Why.** This is the guard on `expected_cost`'s bias toward terseness — which
optimises for fewer tokens, not better answers. A quality *term inside* the cost
function would just be traded against; a floor cannot be.

**What would change it.** Nothing. Making quality tradeable against price is the
failure this prevents.

### 7.2 Dimensions, never composite

**Decision.** Gates read efficacy and assurance directly.

**Why.** Composite renormalises over whichever dimensions were present and is
dominated by cost — Opus scores 100 on every quality dimension and lands at 67.
Routing on it would let a **dashboard weighting change silently re-route
production traffic**.

**What would change it.** Nothing while composite is `equal-weight-non-nil`.

### 7.3 ⚖️ Thin data is a no-op by default

**Decision.** `on_insufficient_data: ignore`. Excluding is opt-in.

**Why.** A gate excluding every unmeasured candidate would, on a fresh tenant,
exclude **all** of them and fail every request. A quality control that takes the
service down when it has no evidence is worse than no control.

**What would change it.** A tenant for whom routing on unmeasured quality is
unacceptable — which is exactly what the opt-in is for.

---

## 8. Engineering constraints

### 8.1 RE2, not Hyperscan, in the matcher

**Decision.** Corrected from an earlier draft that argued from deployment
constraints.

**Why.** Argued from **expressiveness parity and problem shape**: both are
automata-based, neither supports backreferences or arbitrary lookaround, and
Hyperscan is *more* restrictive on anchors. The matcher's job does not need what
Hyperscan adds.

**Not precluded.** Hyperscan may still be added in the backend; it is already in
the proxy layer.

### 8.2 ⚖️ `go-aiqg-resilience` holds things that are not resilience

**Decision.** Affinity, selection and synthetic identification live in a module
named for resilience.

**Why.** It is in practice the shared **routing-decision contract**. A separate
module per concept would mean another sibling `replace` in two services and
another thing to keep in step, to buy a more accurate name. Renaming churns
every import.

**Accepted debt, stated in the package comment rather than hidden.**

**What would change it.** A fourth or fifth unrelated concept landing there —
at which point rename once, thoroughly.

### 8.3 Sibling `replace` requires a matching line in every build path

**Not a decision — a recurring failure worth a control.**

Adding a sibling `replace` to `go.mod` requires:

1. a **CI checkout** step (broke dashboard-be `main` after step 0),
2. a **Dockerfile `COPY`** (caught pre-build at step 5, gateway),
3. a **Makefile rsync AND a second Dockerfile `COPY`** (caught pre-build at
   step 5, dashboard-be — the rsync alone still failed).

Three instances, same cause: `go.mod` gives no hint those paths exist. All the
files now carry the warning, but **comments are not a control**.

**Recommended:** a CI job that adds a sibling replace to a scratch module and
asserts the image still builds — or simply builds the image on every PR.

---

## 9. Rollout posture

**Every new routing behaviour ships off by default** — `AIQG_BREAKER_ENABLED`,
`AIQG_AFFINITY_ENABLED`, per-rule strategies and gates unset.

**Why.** They change which provider serves a request. Deploying and enabling
should be two decisions, so a deploy can be verified for regressions before any
behaviour changes.

**What would change it.** Enough production evidence to make a feature the
sensible default — which is a per-feature judgement, not a blanket one.

---

## 10. Suggestions (step 9)

### 10.1 The conditions were chosen by measuring which ones could fire

**Decision.** Three conditions ship: `findings_not_acted_on`,
`pin_without_fallback`, `cheaper_model_available`. The plan's forward reference to
"policy classes per §10.4" pointed at a section that was never written, so there
was nothing to implement against.

**Why.** Rather than invent a taxonomy, each candidate was checked against
production on 2026-08-22 for whether it could produce a defensible verdict. One
fires (HIPAA, 48 governed findings), one is configuration-only, and one abstains
because the verbosity table holds 4 rows against a floor of 100.

**What would change it.** New conditions as new data becomes trustworthy — the
model registry (blocked on issues #2–#6) unlocks capability-based advice, and the
quality table clearing its floor of 200 unlocks quality-based advice.

⚖️ **Close call.** Shipping `cheaper_model_available` knowing it cannot fire. The
alternative — omit it until the data exists — would have left the surface looking
like it had checked cost and found nothing. An operator would then never learn
that sending more traffic is what unlocks the advice.

---

### 10.2 Abstention is a reported outcome, not silence

**Decision.** Conditions return `fired` / `clear` / `insufficient_evidence`, and
the third renders in the UI with the condition's `Requires()` text.

**Why.** "We have no suggestions" and "we could not evaluate three of five
conditions" are different facts, and only one of them is reassuring. This is the
same discipline the verbosity and quality work already earned: a measurement
below its floor must say so rather than silently degrade to a guess.

**What would change it.** Nothing foreseeable. If conditions ever outnumber what
fits on a screen, the abstentions collapse into a count that expands — they do
not disappear.

---

### 10.3 Only governed findings count toward the evidence

**Decision.** `findings_not_acted_on` counts findings only for patterns the
bundle has an **enabled, non-`log`** rule for.

**Why.** HIPAA's tenant produced 36 `aiqg-bloated-context` findings in the
window, all governed by `log` rules. Counting them would have advertised 84
findings where enforcing touches 48. Evidence that overstates the case is how an
inbox stops being read.

**What would change it.** Nothing — but note the corollary: a bundle whose acting
rules govern nothing that fired stays `clear`. Compliance is in exactly that
state today (1 finding on its tenant, `aiqg-bloated-context`, which it logs), so
it correctly produces no advice.

---

### 10.4 Accepting is a decision, not an action

**Decision.** No apply endpoint. Accepting sets status, records who and when, and
returns the next step in words. A test asserts `/suggestions/:id/apply` does not
exist.

**Why.** The step's acceptance criterion is that no suggestion can activate a
change without human approval. A system that can act on its own advice is one
nobody can hand to a compliance officer — and the enforcement dry run already
exists to make the change reviewable before it is made.

**What would change it.** Nothing at this layer. If an "apply" is ever wanted it
belongs behind the dry run, as a confirmed action on a screen showing projected
impact — not as a button on a recommendation card.

---

### 10.5 A dismissed suggestion is never resurrected

**Decision.** The store's natural key is `(tenant, condition, subject)`. Re-running
refreshes evidence in place; `dismissed` and `accepted` keep their status.

**Why.** Dismissal has to mean something. A condition that keeps holding would
otherwise re-open its suggestion on every evaluation, and an inbox that ignores
your decisions is one you learn to ignore back.

**What would change it.** A "snooze until conditions change materially" would be
a better third option than the current binary, if operators start dismissing
things they actually intend to revisit. Review when dismissals outnumber accepts.

---

## Open, unresolved

| # | Question | Blocked on |
|---|---|---|
| 1 | Does an experiment's model swap survive a fallback? | Step 6+ interaction |
| 3 | Whose affinity key wins when caller and tenant disagree? | Proposed: the caller's |
| 4 | Does `time_window` belong in the matcher? | Not started |
| 5 | Is `workflow_type`'s doc wrong, or its code? | Doc says MVP must reject; code matches on it |
| 7 | Does `switching.dwell` apply across a fallback? | Probably not — a failover is not a price decision |
| — | Errors-page fallback breakdown | Chain position/reason into Timescale |
| — | Prompt-cache `auto` placement engine (P2) | Probe blind spot (§4 of measurements) |
| — | Route-level `prompt_cache` config | Mode is header + global only |
| — | Condition set beyond the three that ship | Model registry #2–#6; quality table clearing its floor of 200 |
