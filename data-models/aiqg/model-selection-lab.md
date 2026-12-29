# Lab ▸ Model selection — design

**Date:** 2026-12-06 (phase D plan added 2026-12-08, §10a) · **Status:** phase 0 (BE-1, BE-7) built in aiqg-dashboard-be#368; phase A live in aiqg-ui 0.46.0; phase B backend (BE-2, BE-3) built in aiqg-dashboard-be#370 and BE-4 in tas-llm-router#295, not yet deployed; **phase D0 and D1 (workload classes) built in PRs, not merged or deployed (§10a.6)** · **Route:** `/lab/models` in `aiqg-ui` · **Scope:** the page, the reads behind it, and the three actions it may start. Companion to [`model-fit.md`](./model-fit.md) (backend, P0–P5) and [`model-fit-ui.md`](./model-fit-ui.md) (UI).

> **The question the page answers.** *"If this workload moved to model X, what would happen to quality, cost and speed, on our own traffic?"* It answers before anyone switches.
>
> **Reports ▸ Model choice** (`/reports/model-economics`) is the backward-looking counterpart: what the models we use have cost us. This page looks forward. It is a Lab page. Nothing on it touches live traffic until someone starts an experiment, and a shadow comparison only bills replays. It never reroutes a request.

---

## 0. Summary

Pick a **segment**: a workload as the platform already classifies it, or a locale group from a pack. The page lists **every model the gateway catalogue serves**, compares each against the model serving that segment today, and shows quality, cost per request and speed. Each figure sits on one **evidence tier** (live, shadow, imported, simulated), carries its own sample size, and is never blended with another tier. Below the sample minimum, a cell says how much more data it needs instead of showing a number. The page can start three things: a shadow comparison, an experiment, or a route-rule draft that opens in Govern and is not applied.

On today's data the page is mostly honest emptiness, and it is designed to be. As of 2026-12-06 the only tenant with comparison-grade volume has it **because of simulated events**. §9.1 describes a defect that let those events into the tables that gate live routing; BE-1 fixes it (built, aiqg-dashboard-be#368) and must be deployed before this page ships.

---

## 1. What already exists, and what this design relies on

Everything below was checked against `origin/main` on 2026-12-06.

| Capability | Where | State | Used for |
|---|---|---|---|
| Gateway catalogue: per-provider `supported_models` with `input_cost_per_1k`, `output_cost_per_1k`, capability flags and `unpriced` | tas-llm-router `internal/types/capabilities.go:59-64` (`Unpriced`, "zero cost fields are ambiguous (free vs. unknown)"); set at `internal/config/providers.go:192`; served by `GET /v1/capabilities` (`internal/server/server.go:1063`, handler `:3213`) | live | the candidate list and prices |
| A vendor added by ConfigMap alone | `internal/config/providers_file.go:13-33` (`PROVIDERS_FILE`, R6); live since router 5.123.0 | live: Ollama `qwen2.5:0.5b`, declared `$0`, on 2026-12-06 | constraint 1 |
| Provider list with display names | `GET /v1/providers` (`server.go:1059`, `internal/server/provider_details.go:13-21`); dashboard-be `GET /api/v1/account/credential-providers` (`provider-credentials.md` §11, line 128); UI `credentialProvidersSlice.ts:1-25` | live | provider names and labels |
| The dashboard's proxy to the catalogue | aiqg-dashboard-be `internal/handlers/gateway_read.go:74` (`GET /api/v1/gateway/capabilities`); cached by `internal/handlers/provider_catalogue.go:123-262` | live | the server-side join (§6) |
| UI price reader: `$0` and unpriced kept apart | aiqg-ui `src/services/dashboardApi.ts:2366-2392` (`ModelPrice.unpriced`, `isPriced`) | live | "Free" vs "—" |
| Measured verbosity per `(model, workflow)`: truncated and synthetic excluded, floor 100 | aiqg-dashboard-be `internal/store/verbosity.go:103-123`; floor `go-aiqg-resilience/selection.go:209` | live | live-tier output length |
| Measured CLEAR per `(model, workflow)`, with the judged score kept separate, floor 200 | `internal/store/quality.go:104-107, 197-200`; struct `go-aiqg-resilience/signals.go:232-262`; floor `signals.go:155` | live | live-tier completion and judged quality |
| `GET /model-verbosity`, `GET /model-quality` | `internal/handlers/model_economics.go:37-38` | live | reused |
| Fit per `(model, workload_class, evidence_tier)` | `internal/store/workload_fit.go:29-65`; handler `internal/handlers/workload_fit.go:44-87` (`gating_tier: proxy_live`) | **built; 0 rows in prod** (checked 2026-12-06) | imported tier |
| The fit worker writes the `imported_trace` tier only | `internal/workloadfit/fit.go:131,143` | built | imported tier |
| Workload class space: seed classes and their origin (`global`/`seed`/`declared`/`clustered`/`residual_variance`) | aether-shared `go-aiqg-workload/classes.go:44-48`, `seed.go:45`, `UnseparableIntents` `seed.go:164` | built | grouping by workload |
| Customer labels and the rule learner | `internal/handlers/workload_label.go:45-47` | live | grouping by a named workload |
| Experiments: lifecycle `draft → dry_run → running → paused → completed → archived` | `internal/handlers/experiments.go:52-59`; UI `src/pages/ExperimentsPage.tsx:170-185` | live | the experiment action |
| "Go live" confirmation: the one transition that reroutes | aiqg-ui `src/pages/ExperimentsPage.tsx:283-284`; wizard copy "An experiment splits live traffic…" `src/components/experiments/ExperimentWizard.tsx:178` | live | the experiment guard |
| Shadow eval: replays the control arm against each variant and runs a pairwise judge. Each experiment declares its own rate in `guardrails.shadow_eval_pct` | tas-llm-router `pkg/aiqg/experiments/experiments.go:61-80, 318-337`; `internal/server/judge.go:294-370` | built; the global default is 0 | the shadow action |
| Shadow records paired token usage for both arms (#183) and the replay's truncation | `internal/server/judge.go:641-683` (`judge_pairwise`, `shadow.variant_*_tokens`, `variant_truncated`) | built | shadow-tier cost on the candidate's own verbosity |
| Verdict: non-inferiority with ε = 0.05, a 5% objective win, n ≥ 30 per arm, z-test at p < 0.05 | `internal/handlers/verdict.go:13-31, 152-170` | live | experiment results |
| Judge calibration against human signals | `internal/handlers/calibration.go:27-44` (`GET /judge/calibration`) | live | the "how far to trust the judge" line |
| Reviewer agreement by locale tier × model, simulated and real kept apart | `internal/handlers/reviewer_agreement.go:20-47`; `internal/store/reviewer_agreement.go:17-40` | live | simulated locale figures (phase A) |
| Pack locales and tiers | `internal/simulate/loc.go:116-129` (`LocaleTier`: high/mid/low); estimates `loc.go:143-166`; regional models `loc.go:40-87` ("Simulation only: none is in the gateway's routing catalogue", line 41-42) | live (pack metadata) | locale groups |
| Simulated model tiers mapped to Claude models | `internal/simulate/spec.go:120-136` (`TierModel`) | live | see §9.3 |
| Imported traces scored and priced separately from gateway events | `internal/handlers/imports_score.go:20-25` (writes `aiqg.imported_event_metrics`, never the gateway hypertable) | live | imported tier |
| Lab gate | aiqg-ui `src/config/lab.ts:85-121` (`useLabAccess`, `lab_access` from `GET /api/v1/me`, falling back to the admin check); experiment writes are server-gated on the same rule since BE-7 (aiqg-dashboard-be#368, `internal/handlers/lab_access.go`); since Plan #23 B7 the rule also admits a team's modelling access, and archive and `POST /imports/score` are gated too (org-structure-and-attribution.md §8.1.3, §10.2); other Lab APIs are gated by tenant only | live (BE-7 built, not deployed) | access |
| Lab banner text | aiqg-ui `src/components/lab/LabChrome.tsx:19` | live | chrome |
| The placeholder this replaces | aiqg-ui `src/config/lab.ts:65-71`, `src/App.tsx:201`, `src/pages/lab/LabPlaceholderPage.tsx` | live | — |
| Route-rule matchers: `url_path`, `source_app`, `vendor`, `model`, `customer_header_match`; `workflow_type` reserved | `route-rule.md` §2 lines 74-86; aether-shared `go-aiqg-matcher/matcher.go:42-54` | live | the draft-a-rule action |
| Route rules default to `enabled=false`, `mode=disabled` | `route-rule.md` lines 66-72 | live | "draft, not applied" |
| Route-rule failover chains are applied (the gateway walks a matched rule's `fallback.chain`) | `routing-decision.md` §5.4; **AIQG-134** shipped 2026-12-07, on for every tenant (tas-llm-router#299) | live | the page no longer warns about it (phase E) |

**Does not exist yet:** a `shadow_replay` evidence tier in the fit store (the tiers are `proxy_live`, `imported_trace` and `offline_corpus`, `workload_fit.go:31-33`); a `simulated` tier anywhere except the reviewer-agreement split; gateway-side inline workload classification, so **no `proxy_live` row can carry a `workload_class`** (model-fit memo, "Why nothing gates yet"); a body for `CheaperModelAvailable`, which still returns `nil, nil` (`internal/suggestions/conditions.go:247-288`); a locale label on live events (the dimension reader takes `raw.data.target_locale`, a simulated-only field, `internal/timescale/event_dims.go:33`; 0 live events carry it); a route-rule matcher for a workload class or a locale; `shadow_eval_pct` in the UI's guardrail type (`dashboardApi.ts:2883-2886` has only `max_traffic_pct` and `objective`). (A versioned price table, `/v1/pricing`, was on this list until phase E built it, BE-9.)

---

## 2. Purpose and the questions the page answers

1. **What serves this segment today, and what does it cost per request?** (live)
2. **Which models could serve it?** All of them, from the catalogue. A model that lacks a capability the segment uses (for example tool calls when the segment's requests carry tools) is listed with the reason it cannot take the work, not dropped.
3. **For each candidate, what does each tier of evidence say about quality, cost per request and speed, and how much of it is there?**
4. **Where the evidence cannot separate two models, the page says so:** "No difference we can detect", with the sample size and the size needed to detect a given gap.
5. **What is the next step, and what does it risk?** Shadow (costs money, no user impact), experiment (splits live traffic), or a rule draft (applies nothing).

What it does **not** answer: whether a model is correct on this workload in an absolute sense (§5.3), or anything about another tenant's traffic.

---

## 3. Users and access

- **Who:** administrators and holders of `aiqg-lab` (`LAB_ACCESS_TEXT`, `lab.ts:88-89`), typically the ML/AI team and subject-matter experts. A Lab reader evaluating a switch is not necessarily the person allowed to apply one.
- **The UI gate** is `useLabAccess()` (`lab.ts:106-121`). Anyone else who reaches `/lab/models` gets `LabNoAccess`, as on every Lab page.
- **The backend gate is weaker than the UI's.** Lab APIs check the tenant only. *(BE-7, built in aiqg-dashboard-be#368, closes this for the experiment writes; BE-2 must still check it.)* The new read (§6.2) **must** check `lab_access` on the server, and so must the two writes it leads to: experiment create and transition, which run with `shadow_eval_pct` set. A shadow comparison spends the tenant's money. Recommendation in §11, D3.
- **Who can go live.** Starting the `running` transition stays where it is today (the Experiments page and its confirm). Route rules are saved in Govern under that page's own permissions. This page never holds either permission itself.

---

## 4. Page structure and copy

Layout follows the Lab template (`DESIGN-GUIDE.md` §9 "Lab"): banner, the Lab header with "Back to AIQG", the left menu (a scrolling row on a phone), then cards. Tokens are the Lab palette (`aiqg-lab-*`, guide §5). Status chips are the guide's §4 chips, and they are used **only** for the incumbent's own target state. A comparison is not a target, so candidates never get an on/off-target chip.

### 4.1 Banner (unchanged)

"You are in the Lab. Nothing here touches live traffic until an experiment is started, and simulated data is always labelled." (`LabChrome.tsx:19`)

### 4.2 Header and verdict

Eyebrow: `Lab · Model selection · <segment label> · last 7 days`.

The verdict is one sentence built from the evidence. It never restates a number that is below its minimum. Templates, in priority order:

| Condition | Verdict |
|---|---|
| A candidate has live or shadow evidence above its minimum, is cheaper per request, and has no detectable quality loss | "**gpt-5.4-mini** costs 18% less per request than **claude-haiku-4-5** for Support answers, with no quality difference we can detect in 412 shadow pairs. Run an experiment to confirm before switching." |
| Evidence exists but separates nothing | "No candidate is cheaper per request than **claude-haiku-4-5** for Support answers with enough evidence to say so. 2 comparisons are collecting data." |
| Only simulated evidence exists for the segment | "Every figure for this locale group is a simulated estimate from the EV Training & Localization pack. Nothing here has been measured on your traffic." |
| Nothing measured | "Nothing has been measured for Support answers yet. Start a shadow comparison to collect evidence without changing what users get." |

No "Why?" control on this page in phase A, because Ask had no subject kind for a comparison (guide §8.12). It has one now: the `model_selection` subject (phase E) puts "Why?" on every workflow and locale-group comparison row, and since 2026-12-13 on every workload-class row (§10a.7).

### 4.3 "What are you choosing for?": the segment picker

Two tabs, a segmented control (guide §8.19):

- **Workloads.** One row per segment, with volume and share of spend over the window. Each row carries a **grouping-source chip**:
  - `Measured on your traffic`: a workflow from the gateway's own classification (`model_verbosity.workflow`), or a declared or clustered class with local `separation_evidence`.
  - `Your label`: a class from a customer label (`workload_label.go`), with its learner state (usable / restates filter / nothing learnable).
  - `Seed prior, not tested on your traffic`: a `global` or `seed` class with no local separation evidence. This is the wording `model-fit.md` §4.2a line 190 commits to.
- **Locales.** One row per pack locale group (§4.6). Chip: `Pack metadata`. Locale tiers come from `simulate.LocaleTier` (`loc.go:125-129`) and are not measured. Each row also says whether any live traffic carries a locale label. Today none does.

A segment with no live traffic still appears if any tier has evidence for it. A segment with no evidence anywhere does not appear; the empty state (§7) explains.

### 4.4 Evidence key (always visible, above the table)

Four chips, the same chips used on every number:

| Chip | Meaning, as printed | May justify a switch? |
|---|---|---|
| **Live** | Measured on requests your gateway served. | **Yes.** The only tier that can. |
| **Shadow** | Real requests from your traffic replayed to the candidate. Users still got the current model's answer. | No. It motivates an experiment. |
| **Imported** | From traces imported into the Lab (for example Claude Code). Single vendor by construction. | No. |
| **Simulated** | An estimate built into an industry pack. Not a measurement. | No. Simulated figures are never compared with any other tier. |

Line under the chips: "Each number shows the evidence it rests on. Numbers from different evidence are never added together or averaged."

### 4.5 Today's model (incumbent strip)

"**claude-haiku-4-5** (anthropic) serves 94% of Support answers · $0.87 per 1,000 requests `Live n=36,043` · finished cleanly 99% `Live` · judged quality 0.81 `Live, 212 judged of 1,180 (18%)` · median 1.4 s `Live`". The incumbent's own target chip (guide §4) appears here only if the segment maps to a unit with a target. Today none does, so none is shown.

### 4.6 Candidate comparison

One **row per catalogue model**, grouped:

1. **Can take this work.** Every catalogue model whose capability flags cover the segment.
2. **Cannot take this work as configured.** Each with its reason, for example "No tool calling (supports_functions: false)" for `qwen2.5:0.5b` on a tool-using segment. Collapsed to one line with a count. Nothing hidden.
3. **Simulation only, not in your gateway.** This group appears only on the Locales tab: the pack's regional models (`loc.go:59-87`). No actions.

Columns, per candidate:

| Column | Content |
|---|---|
| Model | `model` (mono), provider display name, and a price chip: `Free` for a declared $0, `Unpriced` for `unpriced: true`, nothing otherwise. Capability notes in muted text. |
| Quality vs today | One line per tier that has evidence, each tagged. See §5.3 for exactly what each line can say. |
| Cost per 1,000 requests | The candidate's own verbosity times its own prices, per tier. The delta against the incumbent appears only when both sides are above the minimum. `—` for unpriced. `$0.00 Free` for a declared $0. |
| Speed | Median and p95 seconds, live or shadow only. Simulated speed is not shown, because pack latencies are invented. |
| Evidence | `n / minimum` per tier, as a meter with a target marker at the minimum (guide §8.5). Below the minimum: "Needs 8 more shadow pairs". |
| Next step | At most one primary action per row (§6.4). |

Sort order: rows with comparable evidence first, ranked by cost per request with no detectable quality loss; then rows collecting evidence; then rows with none. It never sorts by list price.

Phones (below 768px): the table becomes one card per candidate, keeping the column order as labelled rows. The first column stays visible when the table scrolls on a tablet (guide §7).

### 4.7 "What the quality figure can and cannot show" (a fixed card, collapsed after the first visit)

> **Finished cleanly** is the share of answers that ended normally rather than being cut off or blocked. It cannot see a wrong answer: a confident wrong answer that finishes cleanly scores the same as a right one.
>
> **Judged quality** is a second model grading a sample of answers. On a public benchmark of human preferences, our live grader agreed with people on about 71% of the comparisons it decided. A single human reviewer agrees with the majority about 84% of the time, so no grader can be expected to do better than that. Treat a small judged gap as noise.
>
> **Shadow preference** asks the grader which of two answers to the same request is better. Ties are reported as ties, never as wins. A forced choice between two answers agrees with people little better than a coin toss on our tests, so a shadow preference near 50% means "no difference we can detect", not "equal".
>
> **Reviewer and outcome signals**, where your team or your systems report them, are the strongest evidence of correctness. They are shown separately with their coverage.

Sources: `pkg/clear/efficacy.go` per `model-fit.md` §3 G2 (line 69); `tas-aiqg/validation/RESULTS-W1-judge-vs-human.md` (branch `docs/aiqg-datasets`), via the memo "AIQG efficacy saturation". The figures quoted are the corrected ones: ties counted as abstentions (AIQG-36).

### 4.8 Locale groups (Locales tab)

The guide's three plain-word groups (`DESIGN-GUIDE.md` lines 184-186), mapped one to one from the pack's tiers:

| Group, as printed | Pack tier | Locales (ev-localization v3) |
|---|---|---|
| Translates well on any model | `high` | French (Canada), Spanish (US), English (Canada) |
| Needs a larger or regional model | `mid` | Chinese (Simplified), Chinese (Traditional), Vietnamese (US), Korean (US) |
| Needs human review whatever the model | `low` | Tagalog (US), Punjabi (Canada), Haitian Creole (US), Inuktitut (Canada) |

Heading note, always shown: "Groups come from the pack's metadata, not from your traffic. All figures below are simulated estimates from the EV Training & Localization pack (v3). Regional models are simulation only: your gateway cannot call them." Under each group: candidate rows with the `Simulated` chip on every number. The "needs human review" group's verdict line is fixed: "Human review is needed whatever the model. The pack routes every output here to review."

A locale group gains a live column only when live events carry a locale label (§6.2, BE-6). **As built (phase C, aiqg-ui#311):** the Locales tab draws a "Live · your labelled requests" column when the response's `live_locale_labels` is true: cost per 1,000 (with `vs_incumbent`), finished cleanly and median speed, each with its own Live chip and "Needs N more" below its minimum, and no judged figure (judge rows are keyed by workflow, not locale). The Simulated column sits beside it and the two are never compared. Without labels the page says how to get the column: send `TAS-Labels: locale=<tag>` (`target_locale=<tag>` works too). The heading note above changes with it: with live labels it says the Live column is measured on your labelled requests and the Simulated column is the pack's estimate. Labelled locales the tier table does not know are listed as "in no group".

**Locale actions (phase C2, 2026-12-11; §9.4, D4; rule drafts 2026-12-13).** A locale group offers the same evidence-led actions as a workflow row, in the same order:
- **Shadow first, then experiment.** Both are enabled only when the group has **live labelled requests in the window**. The server's `cohort_expressible` says so, and the page also checks that the group itself has live evidence. A group with only simulated estimates keeps both disabled: "Simulated estimates cannot start one". The pack's estimates never justify an action.
- **The shadow dialog** names the locales the comparison selects (`segment.cohort_locales`) and the labelled request count. It says the list is fixed at create time. It creates the experiment with `cohort_origin` (below) and moves it to `dry_run` only.
- **Start an experiment** opens the wizard prefilled with the locale group, shown read-only in the Cohort step.
- **Draft a route rule** follows the workflow rule: offered only on a candidate with live evidence above its minimum, and then it leads. The draft sends `matcher_origin: {kind: "locale_group", tier, pack}` with an empty matcher, so the server resolves and records the group's locales (§9.4, `route-rule.md` "Labels rules"). The Govern editor names the locales and the group, and says they are fixed when the draft is saved. The saved rule shows its labels match and its provenance in the rule list and in the edit form. (Until 2026-12-13 this action was disabled with `segment.rule_reason`, because the resolver never received labels; the server no longer sends that reason for a locale group.)

### 4.9 Footer note

**As built (phase E, BE-9):** "Prices are from the gateway's price list `pl-…`, read <time>. A saving approved today is computed against today's prices." The version is the response's `pricing_version` (GET `/v1/pricing` `version`). When the gateway's price list could not be read (router unreachable, or a gateway older than BE-9), the page still renders and says: "The price version is unknown: the gateway's price list could not be read." followed by the catalogue's read time if there is one.

---

## 5. Every figure: source, tier, minimum, empty state

### 5.1 Minimums

| Figure | Tier | Minimum | Source of the minimum | Below it, show |
|---|---|---|---|---|
| Output length / cost per request | Live | 100 completed, non-truncated, non-synthetic requests per `(model, segment)` | `DefaultVerbositySampleFloor`, `selection.go:209` | "Needs N more live requests" |
| Finished cleanly | Live | 200 | `DefaultSignalMinSamples`, `signals.go:155` | same pattern |
| Judged quality | Live | 200 **judged** samples, not 200 samples | `MinJudgedEfficacy` tests `JudgedSamples`, `signals.go:250-254, 297-304` | "Judged 49 of 200 needed" |
| Shadow preference | Shadow | 30 decided pairs to show it; to call a difference, the decided pairs needed for the gap at p < 0.05 with 80% power: 194 to separate 60% from 50%, 783 for 55% (computed by BE-3; this row said "≈150" before) | `minVerdictSamples`, `verdict.go:16`; `pairwise_stats.go` | "Needs 8 more pairs"; "No difference we can detect in 64 pairs; about 194 decided pairs are needed to detect a 10-point gap" |
| Shadow cost per request | Shadow | 30 non-truncated replays | `variant_truncated`, `judge.go:641-650` | as above |
| Speed | Live / Shadow | 30 | same as verdict | "—" with the count |
| Imported cost / outcome rates | Imported | 30 turns per cell, and the rate shown only with its coverage | no floor exists in `workloadfit`; **new**, D5 | "Not observed" when the signal is absent (`workload_fit.go:22-27`) |
| Simulated | Simulated | none: always an estimate | — | the estimate, labelled; never "not enough data" |

### 5.2 Cost

`cost_per_request(m, tier) = E_in(segment) · p_in(m) + E_out(m, segment, tier) · p_out(m)`

- `E_out` is the **candidate's own** mean output tokens on that tier: live from `model_verbosity`, shadow from the paired replay usage (`judge.go:648-650`). An output price about 5× the input price (memo "three cost levers") means verbosity decides the bill. The incumbent's length is never assumed for a candidate. `model-fit.md` §4.6 line 380 allows that assumption only when it is labelled; this page does not use it at all, because a labelled guess is still a guess (D2).
- `E_in` is the segment's input mean. On shadow, both arms answered the same prompt, so `E_in` is shared and the comparison is paired.
- Prices come from `/v1/capabilities` only. **Do not** read the provider-level `cost_per_1k_tokens`: for `ollama` it reports 0.005 / 0.015, a kind-level default, while the model entry declares $0 (live `/v1/capabilities`, 2026-12-06).
- `unpriced: true` → `—` and the label "The gateway has no price for this model." A cost delta is never computed for it, and the gateway refuses `EstimateCost` for it anyway (`internal/providers/interfaces.go:66-70`).
- Declared `$0` → `$0.00` with a `Free` chip. Its delta is shown as "$0 per request, from $0.87 per 1,000". A free model still needs quality evidence before it is called a saving.
- Model economics' per-request figure today is output-only (`ModelEconomicsPage.tsx:307`). This page includes input. Say so in the footnote, so the two pages do not appear to disagree.

### 5.3 Quality

Each tier shows only what it can measure:

| Tier | Line shown | It can say | It cannot say |
|---|---|---|---|
| Live | "Finished cleanly 99%" | truncation, refusals, errors | correctness |
| Live | "Judged 0.81 (212 judged, 18% of answers)" | the grader's view on a sample; self-judged rows already excluded (`quality.go:197-200`) | human-level judgement; anything for a model the grader also is, since those rows are excluded |
| Shadow | "Preferred 21 · tied 6 · not preferred 37, of 64" and the derived "no difference we can detect" | head-to-head on identical prompts | correctness; anything downstream of the answer, since the variant's answer is discarded (`model-fit.md` §4.7) |
| Imported | outcome rates with coverage ("edit applied 92%, on 61% of turns") | objective outcomes for the vendor in the trace | other vendors |
| Live / reviewer | reviewer reject rate, post-edit distance (real reviewers only) | human judgement | — |
| Simulated | the pack's quality estimate (0–100) | the pack author's assumption | anything about any model |

**Separation rule.** A comparison line reads "better", "worse" or "no difference we can detect". It reads "better" or "worse" only when the interval on the difference excludes zero: Wilson for proportions, paired sign test or McNemar for shadow pairs, using the decided pairs. Otherwise it reads "No difference we can detect (n=…)", followed by the n needed for a 5- and 10-point gap. Ties are listed and excluded from the test. **Coverage and accuracy are never blended into one figure** (AIQG-36): the number of judged answers and the judged score are always two numbers.

### 5.4 Speed

Median and p95 seconds from live events (`end_to_end_ms` of successful requests, BE-2), or from shadow replays when they record latency. Since BE-4 (tas-llm-router#295) each shadow row carries `shadow.variant_latency_ms` (the replay's provider call) and `shadow.control_latency_ms` (control's vendor time on the same prompt, forward to last chunk; it includes retries and fallback, the replay does not). Rows recorded before BE-4 have neither, so an older shadow shows "—", "not recorded for replays" (BE-3 `latency.pairs = 0`).

### 5.5 Grouping provenance

| Grouping | Source | Measured or metadata |
|---|---|---|
| Workflow (`single_turn_qa`, `rag`, …) | gateway classification on each event | measured |
| Workload class, `declared`/`clustered`/`residual_variance` with `separation_evidence` | `go-aiqg-workload`, `workload_class` | measured |
| Workload class, `global`/`seed` without local evidence | `classes.go:44-45` | **prior**: chip "not tested on your traffic" |
| Customer label | `workload_label` | the customer's own definition, plus the learner's precision and recall |
| Locale group | `simulate.LocaleTier` | **pack metadata** |

---

## 6. Backend work

### 6.1 Reused as is

`GET /api/v1/gateway/capabilities`, `GET /model-verbosity`, `GET /model-quality`, `GET /model-fit`, `GET /reviewer-agreement`, `GET /traffic-packs/:pack`, `GET /judge/calibration`, `POST /experiments`, `POST /experiments/:id/transition`, `GET /experiments/:id/results`, `GET /me`. Phase A (§10) uses only these.

### 6.2 New and changed

| # | Item | Size | Notes |
|---|---|---|---|
| **BE-1** ✔ built (aiqg-dashboard-be#368) | **Exclude simulated events from `model_verbosity` and `model_quality`.** Add `AND COALESCE((raw->'data'->>'simulated')::boolean,false) = false` beside the synthetic filter in `internal/store/verbosity.go:121` and `internal/store/quality.go:106`. | **S** | **A prerequisite and a live defect**, §9.1. Independent of this page; ship first. **As built:** the filter is in both stores; the judged-score read also drops `response_feedback.simulated` rows (none are `judge` today); `findings_not_acted_on` drops simulated findings. Refresh already replaced each tenant's rows in one transaction (`DELETE` + `INSERT`), so stored simulator-only rows go on the first tick after deploy, see §9.1. |
| **BE-2** ✔ built (aiqg-dashboard-be#370) | `GET /api/v1/lab/model-selection`: the comparison for one segment, server-side join of catalogue × tiers. Gated on `lab_access`. | **M** | Shape below, **as built**. No new tables, no migration. Reads `aiqg.event_metrics` for the chosen window (not the fixed 7-day routing tables), so it serves input + output tokens and latency; the window read is cached 5 minutes per (tenant, days). Classified home-only (realm-role gate). `workload_class` and `label` answer **501** `segment_kind_not_available` with a reason. |
| **BE-3** ✔ built (aiqg-dashboard-be#370) | Shadow aggregate per `(experiment, variant)` reports wins, ties and losses separately, plus the paired token means and the truncated count. Extend `GET /experiments/:id/results` with a `pairwise` block. | **S** | As built: [`experiment.md`](./experiment.md) "Shadow results". Exact sign test on decided pairs. The verdict now reads this block, not `PairwiseWinRate` (AIQG-136, D6; [`experiment.md`](./experiment.md) "The verdict"). `pairwise_win_rate` stays on the wire, deprecated, definition unchanged. |
| **BE-4** ✔ built (tas-llm-router#295) | Record replay latency in the shadow payload (`shadow.variant_latency_ms`). | **S** (router) | Also `shadow.control_latency_ms`, read from the request's own timing collector. dashboard-be declares both (BE-2 PR), so it must be deployed first for them to be stored; in either order nothing breaks. |
| **BE-5** ✔ built (aiqg-dashboard-be#374) | A `simulated` evidence tier for the comparison: aggregate simulated events per `(model, locale tier or workflow)` from `event_metrics` where `simulated = true`, read only by BE-2, **never** written to the routing tables. | **S** | Phase A can read `/reviewer-agreement` simulated `by_tier_model` instead; BE-5 adds cost per request and other packs. **As built:** `ModelSelectionStore.LocaleCells` groups locale-carrying events by `(model, locale tier, simulated, pack)` with `Cells`' figures and exclusions (one SQL builder). It is **pack-scoped**: simulated events carry `raw.data.pack` as `<id>@<version>` (prod: `ev-localization@3`, `ev-maker@1`), and the read matches the id across versions. The tier is the simulator's own `locale_tier` stamp, trusted on simulated events only. Workflow segments already had this tier from BE-2's `Cells`. The store holds no write statement (source guard `TestModelSelectionStoreIsReadOnly_Source`). |
| **BE-6** ✔ built (aiqg-dashboard-be#374) | Read a live locale label: `raw.data.labels.locale` (TAS-Labels, router 5.121.0) beside `raw.data.target_locale` in `internal/timescale/event_dims.go:33`, following the `labelExpr` pattern (`client.go:1946`). | **S** | The only route to a live column on the Locales tab. **As built:** read in the Lab's own locale query (`internal/store/model_selection.go`), not in `event_dims.go`, which serves reviewer signals and was left unchanged. The order is `raw.data.labels.target_locale`, then `raw.data.labels.locale`; a built-in `raw.data.target_locale` wins over both, the `labelExpr` rule. The locale is mapped to a tier through `simulate.LocaleTier` (`loc.go`), case-insensitively, with `_` read as `-`. **A locale the table does not list is placed in no group**: it is reported in `segment.unmapped_locales` and `tier_notes.live`, never guessed into `mid` (which is the simulator's rule for its own traffic). |
| **BE-7** ✔ built (aiqg-dashboard-be#368) | Gate `POST /experiments`, `PATCH /experiments/:id` and `POST /experiments/:id/transition` on `lab_access`, and reject `guardrails.shadow_eval_pct > 0` without it. | **S** | Shadow spends money (§3). **As built:** 403 `lab_access_required` (message names `aiqg-lab` and Settings ▸ Admin); the rule is the one `GET /me` reports, shared in `lab_access.go`; a `shadow_eval_pct > 0` refusal names the shadow. `DELETE` (archive) and every read stay ungated. No machine caller uses these writes (Loki, 30 days: none). **Since Plan #23 B7:** `DELETE` is gated too, and the rule also admits a team's modelling access (org-structure-and-attribution.md §8.1.3). |
| **BE-8** ◐ D1 built in PRs (§10a.6) | Fill the `proxy_live` tier from settled classification of gateway events (D1/D2). Inline classification (D3) is required only to select a class in a cohort or rule. | **M** (D1) + **M** (D2) | Reworded 2026-12-08 (§10a.5): the old wording ("once gateway-side inline classification exists") conflated the inline and settled vantages. **D1 as built:** the gateway stamps `data.workload_features` in its deferred emit and BE-2 classifies at read time, so the page has a Live column per seed class with no table written. Persisted `proxy_live` rows are D2, needed only when a reader other than this page wants them. |
| **BE-9** ✔ built (tas-llm-router, aiqg-dashboard-be, aiqg-ui phase E PRs) | `/v1/pricing` with a price version (`model-fit.md` §4.6). | **M** (router) | **As built:** `GET /v1/pricing` → `{object:"price_list", version, currency:"USD", unit:"per_1k_tokens", table_version, generated_at, models:[{provider, model, status: priced\|free\|unpriced, input_per_1k, output_per_1k, cache_read_per_1k?, cache_write_per_1k?, cache_write_1h_per_1k?}]}`. Rows are the served catalogue, priced by the gateway's own accounting table (`clear.LookupPricing`: a `PROVIDERS_FILE` / `providers.list` entry's declared price first, the in-binary table second), so Ollama's declared 0/0 is `free`; an `unpriced` row has `null` rates, never 0. `version` = `pl-` + the first 16 hex of SHA-256 over a canonical sorted rendering of every row (null written as `-`) and the currency: the same on every replica and across restarts, different after any rate or model change; `generated_at` and `table_version` (`clear.PricingVersion`) are not hashed. Also the `ETag`. Cache rates only for the first-party `anthropic` provider. No effective date: the gateway keeps no price history, so a version names a price list, not when it took effect. dashboard-be reads it in the catalogue refresh (same 5-minute cache), overlays its rates on the `/v1/capabilities` entries so the version names the prices actually used, and stamps `pricing_version` + `priced_at` (also `catalogue.price_version`). A failed read clears the cached list: both are `null`, never a stale version. |

**BE-2 request:**

```
GET /api/v1/lab/model-selection
  ?segment_kind=workflow|workload_class|label|locale_group
  &segment=<id>                # e.g. single_turn_qa, mid
  &pack=<pack id>              # locale_group only
  &days=7                      # 1–30; live and shadow window
```

**BE-2 response, as built** (aiqg-dashboard-be#370, `internal/handlers/model_selection.go`). Every tier block is nullable; null means "no evidence on this tier", not zero. Below a figure's minimum its value keys are **absent** and `needed` says how many more samples it takes. The example is a workflow segment; `//` comments are not part of the JSON.

```json
{
  "segment": {
    "kind": "workflow", "id": "single_turn_qa", "label": "Quick questions",
    "grouping_source": "measured",              // measured | pack_metadata
    "requests": 41210,                          // LIVE requests in the window
    "simulated_requests": 0,                    // simulated, counted apart
    "share_of_spend": 0.62,                     // of the tenant's live spend; null: see "Nullable fields"
    "uses_tools": false, "tools_share": 0.0,    // tools_share null with no live requests
    "uses_structured_output": false, "structured_output_share": 0.0,
    "cohort_expressible": true                  // false + cohort_reason when a cohort cannot select it
  },
  "segments": [                                 // every segment of this kind with evidence, for the picker
    { "kind": "workflow", "id": "single_turn_qa", "label": "Quick questions", "grouping_source": "measured",
      "requests": 41210, "simulated_requests": 0, "share_of_spend": 0.62 }
  ],
  "incumbent": {                                // null when the segment has no live traffic
    "provider": "anthropic", "provider_display": "Anthropic", "model": "claude-haiku-4-5-20251001",
    "share": 0.94, "requests": 38737, "in_catalogue": true,
    "price": { "status": "priced", "input_per_1k": 0.001, "output_per_1k": 0.005 },
    "evidence": { "live": { /* liveBlock, below */ }, "shadow": null, "imported": null, "simulated": null }
  },
  "catalogue": { "available": true, "read_at": "2026-12-06T18:02:11Z", "price_version": null },
  "gating_tier": "live",
  "window": { "days": 7, "from": "2026-11-29T18:03:00Z", "to": "2026-12-06T18:03:00Z" },
  "candidates": [
    {
      "provider": "openai", "provider_display": "OpenAI", "model": "gpt-5.4-mini",
      "display_name": "GPT-5.4 mini",           // omitted when the catalogue has none
      "group": "can_take_this_work",            // | catalogue_unavailable | cannot_take_this_work
                                                //   | not_in_catalogue | simulation_only (served order)
      "in_catalogue": true,                     // null when the catalogue could not be read
      "price": { "status": "priced", "input_per_1k": 0.00075, "output_per_1k": 0.0045 },
                                                // status: priced | free (0/0) | unpriced | unknown;
                                                // the two prices are omitted for unpriced and unknown
      "fit": { "eligible": true, "reasons": [], "notes": [] },
                                                // null for catalogue_unavailable and simulation_only
      "evidence": {
        "live": null,
        "shadow": {
          "experiment_id": "exp_01J…", "experiment_status": "dry_run", "variant": "candidate",
          "window_days": 7,                     // other_experiment_ids omitted: only one arm
          "pairs": 64, "decided": 58, "preferred": 21, "tied": 6, "not_preferred": 37,
          "truncated_excluded": 2, "minimum": 30, "enough": true, "needed": 0,
          "comparison": { "method": "exact_binomial_sign_test", "verdict": "worse", "p_value": 0.0479,
                          "decided": 58, "n_for_10pt_gap": 194, "n_for_5pt_gap": 783 },
          "tokens": { "pairs": 60, "minimum": 30, "enough": true, "needed": 0,
                      "candidate": { "mean_input_tokens": 420, "mean_output_tokens": 140 },
                      "control":   { "mean_input_tokens": 420, "mean_output_tokens": 150 } },
          "latency": { "pairs": 0, "minimum": 30, "enough": false, "needed": 30,
                       "candidate": null, "control": null },   // always an object; arms null below 30 pairs
          "cost": { "cost_per_1k_requests_usd": 0.945,
                    "control_cost_per_1k_requests_usd": 1.17,
                    "control_priced_as": "claude-haiku-4-5-20251001" }   // + "note" when a cost is missing
        },
        "imported": null,
        "simulated": null
      }
    },
    {
      "provider": "ollama", "provider_display": "Ollama", "model": "qwen2.5:0.5b",
      "group": "can_take_this_work", "in_catalogue": true,
      "price": { "status": "free", "input_per_1k": 0, "output_per_1k": 0 },
      "fit": { "eligible": true, "reasons": [], "notes": ["No tool calling", "No structured output"] },
      "evidence": {
        "live": {
          "requests": 5,
          "cost":             { "n": 5, "minimum": 100, "enough": false, "needed": 95 },
          "finished_cleanly": { "n": 5, "minimum": 200, "enough": false, "needed": 195 },
          "judged":           { "n": 0, "minimum": 200, "enough": false, "needed": 200, "of_answers": 5 },
          "latency":          { "n": 5, "minimum": 30,  "enough": false, "needed": 25 }
        },
        "shadow": null, "imported": null, "simulated": null
      }
    }
  ],
  "minimums": { "live_cost": 100, "live_quality": 200, "live_judged": 200, "live_latency": 30,
                "shadow_pairs": 30, "shadow_cost": 30, "shadow_latency": 30 },
  "tier_notes": { "imported": "Imported evidence is keyed by workload class (model_workload_fit), not by workflow or locale, so it cannot be shown for this segment.",
                  "simulated": "This tenant has no simulated events in the window, so there is no simulated tier." },
  "notes": [],
  "pricing_version": "pl-0123456789abcdef", "priced_at": "2026-12-06T18:02:11Z"
}
```

A live block above its minimums carries the values and, against the incumbent, a same-tier comparison:

```json
"live": {
  "requests": 412,
  "cost": { "n": 380, "minimum": 100, "enough": true, "needed": 0,
            "mean_input_tokens": 420, "mean_output_tokens": 140, "cost_per_1k_requests_usd": 0.945 },
  "finished_cleanly": { "n": 412, "minimum": 200, "enough": true, "needed": 0, "value": 0.99, "coverage": 0.97 },
  "judged": { "n": 212, "minimum": 200, "enough": true, "needed": 0, "value": 0.81, "of_answers": 412 },
  "latency": { "n": 410, "minimum": 30, "enough": true, "needed": 0, "median_ms": 1400, "p95_ms": 3200 },
  "vs_incumbent": { "cost_delta": -0.18,
                    "finished_cleanly": { "verdict": "no_detectable_difference", "n_for_5pt_gap": 1568, "n_for_10pt_gap": 392 },
                    "judged": { "verdict": "no_detectable_difference", "n_for_5pt_gap": 1568, "n_for_10pt_gap": 392 },
                    "median_latency_delta": -0.1 }
}
```

A simulated block (only for a tenant with simulated events in the window, or a locale group) is `{ "estimate": true, "source": "simulated_events" | "reviewer_agreement" | "pack_estimate", … }` with `requests`, `mean_input_tokens`, `mean_output_tokens`, `cost_per_1k_requests_usd`, `finished_cleanly` from simulated events, or `quality` (0–100), `reject_rate`, `reviewed`, `verdict_n` for a locale group. It has no minimum, no latency and no comparison.

**Where the build differs from the design shape above it, and why:**

- **Per-figure blocks.** `live` is not one flat `{requests, minimum, enough, needed}`: cost, finished cleanly, judged and latency each have their own minimum (100, 200, 200 judged, 30), so each carries its own `n / minimum / enough / needed`.
- **Shadow nests BE-3's block** (`tokens`, `latency`, `comparison`) rather than flat `mean_*` keys, so the Lab and `GET /experiments/:id/results` share one shape; the paired cost is in `shadow.cost`. `incumbent_cost_per_1k_requests_usd` became `control_cost_per_1k_requests_usd` with `control_priced_as`, because the shadow row records control's tokens but not its model: control is priced at the incumbent's price and the response says so.
- **Added:** `segments` (so the picker needs no second read), `window`, `group`, `in_catalogue`, `price.status: "unknown"` (a model the catalogue does not list, or a catalogue that could not be read; distinct from the gateway's `unpriced`), `tier_notes` (why a tier is null), `vs_incumbent` (same-tier only), `cohort_expressible`.
- **`incumbent` carries its own evidence**, so the strip in §4.5 needs nothing else; candidates exclude the incumbent.
- **`n_for_*_gap`** are 194 / 783 decided pairs (computed), not the "150 / 600" in the earlier example.
- **Imported is always null** for workflow and locale segments: `model_workload_fit` is keyed by workload class and cannot be keyed by workflow (`tier_notes.imported`).
- **Fit differs from phase A in one rule:** a segment whose events request structured output (`raw.data.schema_requested`) makes a model without `supports_structured_output` ineligible; phase A only noted it. Tools: phase A inferred them from `agentic`; BE-2 also counts `raw.data.tools_declared`.
- **Errors.** Every error body is `{"error": {"code", "message"}}`. The Lab-access check runs first, so a caller without it gets 403 whatever the parameters.

  | Status | `code` | When |
  |---|---|---|
  | 403 | `lab_access_required` | no Lab access (`lab_access.go`) |
  | 400 | `invalid_days` | `days` not a whole number from 1 to 30; never clamped |
  | 400 | `invalid_segment_kind` | `segment_kind` missing or not one of the four |
  | 400 | `invalid_segment` | `workflow` without a `segment` parameter (an empty value is allowed: unclassified), or a `locale_group` segment other than `high`, `mid`, `low` |
  | 400 | `invalid_pack` | `locale_group` without `pack` |
  | 501 | `segment_kind_not_available` | `workload_class` or `label`; the message gives the reason |
  | 404 | `pack_not_found` | no traffic pack with that id |
  | 400 | `pack_has_no_locales` | the pack has no localization use case |
  | 503 | `no_event_source` | workflow segment, no Timescale configured |
  | 503 | `packs_unavailable` | locale group, no traffic-pack store configured |
  | 500 | `model_selection_failed` | workflow: the event or judged read failed. Locale group: the pack read or the simulated reviewer read failed |

  The UI keeps the catalogue it read from `/gateway/capabilities` on a 500. A failed **shadow** lookup (experiments list or pairwise read) is not an error: it is logged as a warning and every candidate's `shadow` is null. The route is registered only when the config database is; without it the path is a 404.

**Field rules the example cannot show** (verified against `internal/handlers/model_selection.go` and `pairwise_stats.go` on aiqg-dashboard-be main):

- **Served group order.** `sortCandidates` ranks `can_take_this_work`, `catalogue_unavailable`, `cannot_take_this_work`, `not_in_catalogue`, `simulation_only`. Within a group: evidence first (comparable, then collecting, then none; simulated evidence never ranks a row). Among comparable rows, no detected quality loss before a detected loss, then cost per request (the live cost, else the shadow cost; used to order only, never subtracted). Among collecting rows, the closest to its minimum first. Ties fall to `provider_display`, `provider`, `model`.
- **Groups and what they carry.** `catalogue_unavailable` is every measured model when the catalogue could not be read: `in_catalogue` null, `price.status` `unknown`, `fit` null. `not_in_catalogue` is a measured model the catalogue does not list: `in_catalogue` false, `fit` `{eligible: false, reasons: ["No longer in your gateway: …"]}`. `simulation_only` (locale groups only) is a pack model the gateway cannot call: `in_catalogue` false, `fit` null. Without a catalogue, a locale group's pack models are `catalogue_unavailable` instead.
- **Nullable fields.**
  - `segment.share_of_spend` (and each `segments[].share_of_spend`) is null when the tenant has no live spend in the window, and always for locale groups.
  - `segment.tools_share` and `structured_output_share` are null when the segment has no live requests in the window, and always for locale groups.
  - `catalogue.read_at` is null when `available` is false.
  - `incumbent.in_catalogue` is null when the catalogue could not be read. `incumbent.provider_display` is `""` when the model is not in the catalogue.
  - `incumbent.evidence.shadow` is always null.
- **Omitted, not null.** Absent keys rather than null values:
  - `candidates[].display_name` is absent when the catalogue has none.
  - `price.input_per_1k` / `output_per_1k` are absent for `unpriced` and `unknown`.
  - `live.vs_incumbent` is absent when no figure is comparable (always on the incumbent's own block), and each figure inside it is omitted on its own.
  - `shadow.other_experiment_ids` is absent when one arm shadows the model.
  - Every `shadow.cost` key is absent when it has no value.
  - `finished_cleanly.value` and `coverage` can be absent above the minimum when no answer carries a CLEAR efficacy score. `judged.of_answers` is always present.
- **`shadow.latency` is always an object.** `candidate` and `control` are null until 30 rows carry both arms' latency (`pairs` counts them). Rows recorded before BE-4 carry none, so `pairs` is 0 on an older experiment. `shadow.tokens` follows the same rule with rows carrying both arms' token usage (#183).
- **What makes a `shadow` block appear.** An experiment in `dry_run`, `running`, `paused` or `completed` whose cohort selects the segment and which has a non-control variant with `override.model`. For a **workflow**, the cohort's `workflow_type` names it and the cohort carries no `labels`: a labelled subset of a workflow is not the workflow's evidence. For a **locale group**, either `cohort_origin` records this tier, or a hand-written cohort constrains only the locale and lists only this group's locales. The pairs are then the group's own labelled requests. The experiment must also declare `guardrails.shadow_eval_pct > 0` (AIQG-138). Before that check, a plain model-swap A/B with no shadow rate also yielded a block with `pairs` 0, which read "Collecting · needs 30 more pairs" forever. An experiment whose rate was set back to 0 after it collected rows no longer shows here; its rows are still on `GET /experiments/:id/results`. The arm shown is the one with the most decided pairs in the window (tie: the newest experiment). Its counts are over rows since `window.from`, unlike `GET /experiments/:id/results`, which is unbounded. The unclassified segment (`segment=""`) never has a shadow block.
- **`shadow.cost.note`** says why a cost is missing. When two reasons apply it is comma-joined, for example `candidate_unpriced,control_unpriced`:

  | Value | Meaning | Keys then absent |
  |---|---|---|
  | `needs_more_pairs` | fewer than 30 rows carry both arms' tokens, so there is no paired mean to price | both costs and `control_priced_as` |
  | `candidate_unpriced` | the candidate's `price.status` is `unpriced` or `unknown` | `cost_per_1k_requests_usd` |
  | `control_model_unknown` | the segment has no live incumbent, and the shadow row records control's tokens but not its model, so there is nothing to price them at | `control_cost_per_1k_requests_usd`, `control_priced_as` |
  | `control_unpriced` | the incumbent (whose price control is charged at) is `unpriced` or `unknown` | `control_cost_per_1k_requests_usd`; `control_priced_as` still names the incumbent |

- **Locale-group responses** (as built in phase C, aiqg-dashboard-be#374) also carry:
  - `segment.pack`, `pack_version` and `locales` (the pack's locales in this tier);
  - `live_locale_labels`, true when the tenant has live events in the window whose TAS-Labels carry a locale, in any group;
  - `unmapped_locales`, a list of `{locale, requests}` for labelled live locales the tier table does not know (absent when there are none);
  - `cohort_expressible`: true when the group has live labelled requests in the window, otherwise false with a `cohort_reason` (as built 2026-12-11, D4; before that it was always false);
  - `cohort_locales`: the locales a cohort for this group selects, which is every locale the tier table places in the tier;
  - `rule_reason`: no longer sent for a locale group since 2026-12-13 (route rules can select one); the field remains for any segment no rule can select;
  - a `shadow` block per candidate from shadow comparisons on this group (above), and `tier_notes.shadow`.

  `segment.requests` counts the labelled live requests in this group, and `simulated_requests` counts this pack's simulated requests in it. `segments` lists `high`, `mid` and `low` with the same two counts.

  The **incumbent** is the model serving most of the group's labelled live requests, and null without any. A candidate's **live** block has the workflow shape and minimums, with `vs_incumbent` within live only. Its `judged` stays at `n: 0`, because judge rows carry a workflow, not a locale.

  The **simulated** block takes the first of these that has data:
  - `source: "simulated_events"`, from this pack's simulated events in the window: `requests`, `mean_input_tokens`, `mean_output_tokens`, `cost_per_1k_requests_usd` at the model's own catalogue price, and `finished_cleanly`. The cost is absent for a model the gateway cannot call. The reviewer fields `quality`, `reject_rate`, `reviewed` and `verdict_n` are kept beside these when present.
  - `reviewer_agreement`.
  - `pack_estimate`.

  Other rules:
  - A labelled model that the catalogue does not list is `not_in_catalogue`.
  - A pack model that the gateway cannot call is `simulation_only`, whether it appears in simulated events or only in reviewer rows.
  - `tier_notes` has `live`, `shadow`, `imported` and `simulated`. Without labels, `live` says how to get the column.
  - Every candidate's `shadow` is null.
  - `fit` checks only the gateway's `unavailable` status.
  - The locale read is cached 5 minutes per (tenant, days), like the workflow read. On prod it took about 1.8 s for 7 days on the largest tenant and 13 ms on the demo tenant (2026-12-07).
- **Unclassified workflow** (`segment=""`): `cohort_expressible` false with `cohort_reason`.

**Query cost on live volumes** (read-only, 2026-12-06). The window read detoasts each event's payload once to split simulated from live. Largest tenant (`d3ea7d6d…`, 137,337 events in 30 days, 99.5% simulated): **≈2.0 s for 7 days, ≈5.2–5.5 s for 30 days**; the next tenant (635 events): 6–50 ms. The judged and shadow reads on aiqg Postgres: ≤10 ms. Hence the 5-minute per-(tenant, days) cache.

Rules the endpoint enforces so the UI cannot get them wrong: it computes no delta across tiers; it computes no cost for `unpriced`; it sends `needed` instead of a value below the minimum (the value is omitted, not zeroed); a simulated block is present only for `pack_metadata` segments or when the tenant has simulated events, and carries `"estimate": true`; and the candidate list is the catalogue at read time, so a model added by ConfigMap appears on the next catalogue refresh (5-minute cache, `provider-credentials.md` §11.1 line 231) with no code change.

### 6.3 Actions: the requests they make

| Action | Request (existing endpoints) | Guard |
|---|---|---|
| **Start a shadow comparison** | `POST /experiments` with `{name, cohort: <segment's matcher>, variants: [{key:"control",weight:100},{key:"candidate",weight:0,override:{model}}], guardrails:{shadow_eval_pct: N, max_traffic_pct: 0}}`, then `POST /experiments/:id/transition {to:"dry_run"}` | Dialog: estimated replay spend per day = N% × segment requests/day × candidate cost per request. Shown as "about $X a day, billed to <whose key>". Shows "Unknown, the candidate is unpriced" when unpriced. Confirm button names the spend: "Start shadow, about $1.20 a day". States "Users keep getting answers from claude-haiku-4-5." Refused, with the reason, for a segment whose cohort cannot be expressed (§9.4). |
| **Start an experiment** | Opens the existing `ExperimentWizard` (`ExperimentsPage` `onLaunch(initial)`) prefilled: cohort, control = incumbent, variant = candidate override. Starts in `draft`. | The wizard's own copy ("An experiment splits live traffic…", `ExperimentWizard.tsx:178`) and the existing `Go live?` confirm (`ExperimentsPage.tsx:283-284`) are reused, not reworded. The Model selection page never transitions to `running` itself. |
| **Draft a route rule** | Navigates to Govern ▸ Policies, routing tab, with the rule editor (`RoutingManager`, aiqg-ui#143) prefilled: matchers, the candidate as target, `enabled=false`, `mode=disabled`, description citing the evidence (tier, n, date). | Offered **only** when a `live` block (or a completed experiment verdict `promote`) is above minimum. Otherwise the action reads "Draft a route rule: needs live evidence" and explains why. The editor shows: "Saved as a draft. It changes nothing until someone enables it in Govern." **As built (phase E):** the target is the candidate's provider **and model** — `provider_override` + `model_override` (route-rule column added by aiqg-dashboard-be migration 081; the gateway already replaces the request's model with a resolved target's model when it pins the provider) — and, when the segment has an incumbent, `fallback.chain: [{provider, model}]` of the incumbent, so a request the candidate cannot serve goes where it would have gone without the rule. The backend refuses a `model_override` without a `provider_override`, or one the catalogue does not list for that provider (`invalid_model_override`), and validates the chain against the provider/model target (the same provider on another model is an alternative, not a retry). The AIQG-134 warning is gone: chains apply for every tenant since 2026-12-07. |

### 6.4 Which action is primary per row

- No evidence, or below minimum → **Start a shadow comparison** (primary).
- Shadow above minimum, no detectable quality loss, cheaper → **Start an experiment** (primary); shadow becomes secondary ("Extend shadow").
- Live or a `promote` verdict → **Draft a route rule** (primary).
- Unpriced → shadow allowed, with spend "unknown". Experiment allowed. A rule draft is allowed only with live evidence, and the description notes the price is unknown.
- Cannot take this work, or simulation only → no actions.

---

## 7. States

| State | What shows |
|---|---|
| **Loading** | Skeletons in the shape of the picker, the incumbent strip and five candidate rows. No "Loading…" (guide §12). The catalogue and the evidence load separately; the candidate names can render before the numbers. |
| **No Lab access** | `LabNoAccess`, as on every Lab page. |
| **Catalogue unreachable** | Dashed withheld card: "The gateway's model list could not be read, so candidates cannot be listed. Measured figures for models you already use are below." The page still shows the incumbent and its live figures. "Try again." Never fall back to a hardcoded list. |
| **Empty (no evidence for any segment)** | "Nothing has been measured yet. Route traffic through the gateway, import traces in Lab ▸ Imports, or run a pack in Lab ▸ Simulate." Links to each. |
| **Not enough data** (a cell) | The meter at n / minimum, "Needs 95 more live requests". No value. |
| **Only simulated** (a segment) | Verdict from §4.2 row 3; every cell has the `Simulated` chip; a violet-outlined band above the table: "Simulated estimates only. Nothing here has been measured on your traffic." No delta to any non-simulated figure. Actions limited to shadow, where a cohort exists. |
| **An unpriced model** | Price chip `Unpriced`; cost `—` "The gateway has no price for this model"; never `$0`. |
| **A free model** | `Free` chip; `$0.00`; quality still needs evidence before any "saving" wording. |
| **A single model** (the catalogue offers one eligible model, or every other is ineligible) | "Your gateway serves one model that can take this work, so there is nothing to compare it with. Add a vendor in the gateway's provider list to compare." The ineligible group is still listed with reasons. |
| **Incumbent unknown** (segment has no live traffic) | The strip reads "No live traffic in this segment." Candidates show absolute figures per tier with no deltas. |
| **Stale** | A row marked `stale` (`workload_fit.go:60-64`, `signals.go` `Stale`) shows its figure muted with "measured <date>, not refreshed since". It does not count toward the minimum. |
| **Error** (the evidence read) | "The comparison could not be read" with "Try again"; the catalogue list stays. |
| **Simulation off** | The Locales tab still shows the pack's figures if simulated events remain; if they were cleared, it shows the pack's built-in estimates from `loc.go` only, labelled "pack estimate, no simulated traffic in this window". |

---

## 8. UI work

| # | Item | Size |
|---|---|---|
| UI-1 | `LabModelsPage` replacing the placeholder (`App.tsx:201`, `lab.ts:70` drop `placeholder`); `modelSelection` Redux slice keyed by `(segment_kind, segment, days)` | M |
| UI-2 | `EvidenceChip` (four tiers) and `EvidenceMeter` (n / minimum with marker); added to `src/components/ui/` | S |
| UI-3 | Segment picker (Workloads / Locales) with grouping-source chips | S |
| UI-4 | Candidate table and phone cards; ineligible and simulation-only groups | M |
| UI-5 | Quality cell renderer implementing §5.3 (separation wording, ties listed, coverage separate) | S |
| UI-6 | "What the quality figure can and cannot show" card | S |
| UI-7 | Shadow dialog with the spend estimate; `shadow_eval_pct` added to `ExperimentGuardrails` (`dashboardApi.ts:2883-2886`) | S |
| UI-8 | Prefill handoff into `ExperimentWizard` and the Govern rule editor (query-state or a Redux draft; no new pages) | S |
| UI-9 | ✔ "Why?" on a comparison line: the `model_selection` Ask subject (phase E: workflow and locale-group rows; §10a.7: workload-class rows) | M (with backend) |
| UI-10 | Tests: catalogue-driven list (a model added to a capabilities fixture appears with no code change); `unpriced` → `—`; `$0` → Free; below-minimum → no value; no cross-tier delta; contrast pairs for the new chips (`themeContrast.test.ts`) | S |

---

## 9. Findings that change or constrain the design

### 9.1 Simulated events are feeding the routing-gate tables (defect, fix first)

Simulated events carry `data.simulated=true` and deliberately **not** `data.synthetic` (`internal/simulate/spec.go:10-12`), and their `source_app` is `ev-motors-<channel>` (`gen.go:432`), which is not in the synthetic denylist (`go-aiqg-resilience/synthetic.go:46-55`). `verbosity.go:119-123` and `quality.go:104-107` filter only on `synthetic` and the denylist, so simulated events flow into `aiqg.model_verbosity` and `aiqg.model_quality`, which the gateway uses for expected-cost routing and quality floors.

Confirmed in prod on 2026-12-06: tenant `d3ea7d6d…` holds 136,710 simulated events (2026-11-25..12-02) against **3** live events in the last 7 days, and its `model_verbosity` rows include `k-exaone-2.0`, `glm-5.3`, `deepseek-v4-pro`, `qwen3.7-plus` and `HCX-007`, models that exist only in the simulator. `claude-haiku-4-5 / single_turn_qa` shows 36,043 samples, far over both floors. That tenant's expected-cost table is therefore steering on pack estimates. This breaks the rule that only live proxy evidence may gate, and it would make this page show simulated numbers under a `Live` chip. **BE-1 fixes it.**

**Fix built (aiqg-dashboard-be#368), not yet deployed.** Both stores now drop `data.simulated = true`. The refresh already **replaces** a tenant's rows in one transaction (`DELETE … WHERE tenant_id` then `INSERT`, `verbosity.go` `write`, `quality.go` `write`), and runs even when nothing survives, so the stored simulator-only rows are removed by the first refresh after deploy (the worker ticks at boot, then hourly). Both deployments run the worker, so **both must be rolled**: an old pod still ticking re-inserts the simulated rows within the hour. Live check after the roll (aiqg Postgres; expect zero rows, and at most the live `claude-haiku-4-5` / `single_turn_qa` cell with single-digit samples left):

```sql
SELECT 'verbosity' t, model, workflow, samples, updated_at FROM aiqg.model_verbosity
 WHERE tenant_id = 'd3ea7d6d-e72d-4457-93f6-a3c401728434'
   AND (model IN ('k-exaone-2.0','glm-5.3','deepseek-v4-pro','qwen3.7-plus','HCX-007') OR samples > 100)
UNION ALL
SELECT 'quality', model, workflow, samples, updated_at FROM aiqg.model_quality
 WHERE tenant_id = 'd3ea7d6d-e72d-4457-93f6-a3c401728434'
   AND (model IN ('k-exaone-2.0','glm-5.3','deepseek-v4-pro','qwen3.7-plus','HCX-007') OR samples > 100);
```

### 9.2 The shadow win rate counts a tie as half a win

`judge_pairwise` records 0 / 0.5 / 1 (`judge.go:627-630`), and the results handler averages them into `PairwiseWinRate` (`experiments.go:331-338`). The verdict then tests `win_rate − 0.5 ≥ −0.05` for non-inferiority (`verdict.go:156-158, 214`). Ties pull the mean towards 0.5, which is exactly the non-inferior side, so a grader that ties often makes a candidate look safe. This contradicts "ties are not wins". BE-3 reports the three counts. The page tests on decided pairs only. **Resolved for the verdict too (AIQG-136):** it now tests decided pairs with the exact sign test, needs 30 of them, reports ties apart, and treats all-ties as still collecting. On live data (2026-12-07) the one experiment with shadow rows, `shadow verify`, had 4 comparisons, all ties; the old rule read that as non-inferior.

### 9.3 The verdict ranks pairwise above pointwise; W1 found the reverse

`verdict.go:152-153` orders quality evidence "pairwise shadow-eval > pointwise judge > CLEAR composite". The corrected W1 results find pointwise more accurate on the comparisons it decides (~71% for the live grader, ~90% for `gpt-4o-mini` on ~35% coverage). Pairwise reaches 57.5–60%, which at n=40 cannot be told apart from a coin. Pairwise is still the only option in shadow, where a second answer exists, and the memo calls that use valid. The page therefore uses pairwise for shadow and labels its weakness (§4.7). **The verdict now follows W1 too (AIQG-136):** pointwise is primary once both arms have 30 judged answers; pairwise on decided pairs corroborates it, and a significant pairwise loss against a non-inferior pointwise result holds the variant rather than promoting it. Pairwise is primary only when pointwise has not reached its minimum. The full rule is in [`experiment.md`](./experiment.md) "The verdict".

### 9.4 What a cohort or a rule can select: workload classes no, locales by cohort only

Experiment cohorts and route rules share `go-aiqg-matcher`: `model`, `workflow_type`, `source_app`, `vendor`, `url_path`, one `customer_header_match`, and, since 2026-12-11, `labels`. Route rules reject `workflow_type` in MVP (`route-rule.md` line 85). So:
- A **workflow** segment can be a cohort for an experiment. For a rule, it needs the Phase 2 `workflow_type` matcher.
- A **workload class** cannot be selected by a cohort or a rule until the inline classifier exists (D3, §10a.5). Measuring one (BE-8, D1) needs no inline step.
- A **locale group** can be selected by an experiment **cohort** (built 2026-12-11, D4) and, since 2026-12-13, by a **route rule** (below).

**As built (D4):**
- **The matcher** (aether-shared#178, `go-aiqg-matcher/labels.go`) has `{"labels": {"<key>": ["v1", "v2"]}}`.
  - OR within a key, AND across keys. A request without the key never matches.
  - Values are compared trimmed and case-insensitively.
  - `locale` and `target_locale` both mean the request's one effective locale: `target_locale` first, else `locale`, with `_` read as `-`. That is the precedence BE-6 uses to place a live request in a group.
  - A malformed labels matcher fails closed.
- **Capabilities.** `matcher.GatewayCohort` declares `Labels: true`: the gateway has the parsed labels when it matches a cohort. `matcher.GatewayResolve` declared `Labels: false` until 2026-12-13, because the dashboard's policy resolver never received the request's labels; it is `true` from router 5.133.0 (below).
- **The gateway** (tas-llm-router#308, 5.129.0) passes the TAS-Labels that `ParseHeaders` validated into `experiments.ReqAttrs.Labels`. A malformed header is a 400 before routing, so it never reaches a cohort. The gateway also decodes every cohort strictly (`Experiment.UnmarshalJSON`): a cohort with a field it does not know claims **no** request. Default decoding would have read `{"labels": …}` as `{}` (match-all) on an older gateway. **Deploy order is therefore gateway, then dashboard.**
- **dashboard-be** (aiqg-dashboard-be#398) validates every cohort on create and patch with `ValidateFor(GatewayCohort)`: `400 invalid_cohort`.
  - It accepts `cohort_origin: {kind: "locale_group", tier, pack?}`.
  - It resolves the group to its **member locales**, stores them **explicitly** in `cohort.labels.locale`, and records the resolution in `aiqg.experiment.cohort_origin` (migration 083): `{kind, tier, pack, label, locales, resolved_from: "simulate.LocaleTier", resolved_at}`.
  - The members are every locale the tier table places in the tier. That table, not the pack's locale list, places a live labelled request in a group, so the cohort selects exactly the requests the group's Live column measured.
  - A caller that restates the members must restate them exactly: `400 cohort_origin_mismatch`.
  - A cohort patch that changes the locales clears the origin.
  - A body `tenant_id` naming another tenant is `403 cross_tenant`.

**Why explicit members, not a reference to the tier.**
- The gateway matches cohorts and has no tier table, so a reference would need a second copy of it in the router. That is the divergence `go-aiqg-matcher` exists to prevent.
- An explicit list cannot move. A later tier-table edit changes what a **new** experiment selects, never a running one.
- `cohort_origin` keeps the experiment reporting under the group it was created for, and says which table and when.

**Route rules select locale groups (built 2026-12-13).** This was held back on 2026-12-11 because it needed the gateway to send labels to the policy resolver and, it was believed, a resolver cache key that includes them. As built:
- **The gateway** (tas-llm-router 5.133.0) sends the request's parsed TAS-Labels on both resolves, with `labels_supplied: true`.
- **The resolver** (aiqg-dashboard-be) passes them to the same `go-aiqg-matcher` evaluator the cohort uses, so the semantics are identical: OR within a key, AND across keys, `target_locale` before `locale`, case- and `_`-insensitive. A caller that does not declare `labels_supplied` (an older router) has every labels rule skipped, never evaluated.
- **The cache key** turned out not to exist: neither the router nor the resolver caches a resolution (`route-rule.md` §9.1 records what an L1 cache would have to key on, if one is ever built).
- **Precedence** is priority first; at equal priority a labels rule wins; then name (`route-rule.md` "Labels rules").
- **The draft** records `matcher_origin` (migration 084), the route-rule twin of `cohort_origin`, with the same explicit-members reasoning as above. It needs Lab access and is created switched off.

### 9.5 Simulation's model tiers are a hardcoded Claude list, and its regional models are outside the catalogue

`simulate.TierModel` (`spec.go:132-136`) fixes small/mid/large to three Claude models. The regional models (`loc.go:59-87`) are priced from aiqg-import's own table, not the gateway's. That is fine for a pack, which is a fixed scenario, but it means the Locales tab's simulated candidates are **not** catalogue-driven. They are shown in their own "Simulation only" group so constraint 1 holds for everything the page can act on.

### 9.6 The fit table is empty in prod

`aiqg.model_workload_fit` has 0 rows (checked 2026-12-06). The P1 worker exists (`workloadfit/fit.go`) but either has not run for any tenant or has had no imported traces to read. The Imported tier will be empty until it runs. This is worth a backlog check rather than a design change.

**Answered 2026-12-08 (§10a.2): it has never run, because nothing starts it.** Fixed in D0 (§10a.6): the worker now runs in-process, hourly. `workloadfit.Computer` is constructed only in its own test; `cmd/server/main.go:526` mounts the read endpoint and never builds the writer. aiqg-dashboard-be's README says so too ("Nothing in this repository populates `model_workload_fit`"). It is not short of input: TAS (`65ea3247`) has 140 imported Claude Code traces (63,776 turns).

### 9.7 Ollama's provider-level default price

`/v1/capabilities` returns `cost_per_1k_tokens: {0.005, 0.015}` at the provider level for `ollama`, while the model declares 0 / 0. Any consumer that falls back to the provider-level figure would price a free model at OpenAI-default rates. This page reads model entries only. The provider-level block deserves a router fix (omit it, or mark it `default`).

### 9.8 The canvas mockup's Model selection frame

The refresh canvas's Lab frame (`project/Lab.dc.html`) has a "Make the winner policy" button. That action is not one of the three allowed, and it implies applying. Its "Quality score" column renders the bound `cost` field. It also names "Claude, large tier", where this design names models from the catalogue. This document supersedes that frame, as the guide's "this guide wins" rule already implies.

### 9.9 "About 84%" is the human ceiling, not the grader

The 84% figure is single-human agreement with the majority (83.9%, CI 76.2–89.4). The live grader reaches about 71% on the comparisons it decides. The copy in §4.7 states both. Quoting "the judge agrees with humans at roughly 84%" would overstate it.

---

## 10. Phasing

| Phase | Ships | Data | Backend | UI | Ends when |
|---|---|---|---|---|---|
| **0** ✔ built, aiqg-dashboard-be#368 (not deployed) | BE-1 (simulated out of routing tables) and BE-7 (Lab gate on experiment writes) | — | S + S | — | `model_verbosity` for the simulated tenant holds no simulator-only models; a non-Lab user gets 403 on experiment create |
| **A** | The page on **existing endpoints only**: catalogue list with Free / Unpriced / ineligible; Workloads tab by **workflow** with Live cost and quality from `/model-verbosity` + `/model-quality`; Locales tab from the pack + `/reviewer-agreement` simulated `by_tier_model`; experiment prefill; shadow dialog | live per workflow; simulated per locale tier | none beyond phase 0 | UI-1…UI-8, UI-10 (M overall) | Ollama `qwen2.5:0.5b` appears with `Free` and "Needs 95 more live requests" with no code change, and every figure carries a tier chip |
| **B** (backend built: aiqg-dashboard-be#370, tas-llm-router#295) | BE-2 (single read), BE-3 (ties separate, paired tokens), BE-4 (replay latency): Shadow column with paired cost and "no detectable difference" | shadow | M + S + S | swap reads to BE-2 (S) | a shadow comparison started from the page produces a decided-pairs line and a paired cost within its window |
| **C** ✔ built, aiqg-dashboard-be#374 + aiqg-ui#311 (not deployed) | BE-5 (simulated tier for any pack), BE-6 (live locale label) | simulated, live locale | S + S | Locales tab live column (S) | a tenant that sends `TAS-Labels: locale=…` sees a Live column on the Locales tab |
| **C2** ✔ built 2026-12-11 (aether-shared#178, tas-llm-router#308, aiqg-dashboard-be#398, aiqg-ui#328) | D4: `labels` matcher, labels reach the cohort matcher, cohort validation + locale-group resolution recorded at create, a shadow tier per locale group | shadow per locale group | M | Locales tab actions (S) | a shadow comparison started on a locale group with live labelled traffic claims that group's labelled requests and none other |
| **D** | Workload classes as segments, after BE-8 and the fit worker running. **Re-planned in §10a** as D0–D3: the Live column needs settled classification, not inline; inline is needed only for the actions | live per class, imported | L (model-fit P2); §10a splits it S + M + M + L | S | a promoted class shows a Live column (§10a.5 splits this: a *seed* class shows a Live column at D1; *promoted* needs D3) |
| **E** (model-level drafts + BE-9 built; "Why?" in a separate change) | Rule drafts that target the candidate **model** (`model_override`) with the incumbent as fallback, `/v1/pricing` version in the footnote, "Why?" on comparisons | — | M + M | S + M | a drafted rule names `provider/model`, and the footnote names the price list version or says it is unknown |

Phase A is shippable now, after phase 0. It answers the question honestly for workflows and for the localization pack, and it says "not enough data" everywhere else.

---

## 10a. Phase D plan, measured 2026-12-08

Read-only investigation against aiqg-dashboard-be `origin/main` `14568b5` (0.66.0), tas-llm-router `origin/main` `17eabab` (5.126.0) and aether-shared `origin/main` `b1a9f77`, plus live read-only queries on aiqg Postgres, Timescale `tas_events` and Loki on 2026-12-08. In this section "real" means an event with neither `data.simulated` nor `data.synthetic` set and a `source_app` outside the synthetic denylist (`go-aiqg-resilience/synthetic.go:45-56`).

**The short version.** Three findings change the plan:

1. **The Live column needs settled classification, not inline.** Inline is needed only for the actions.
2. **The fit worker has never run**, because nothing constructs it.
3. **No tenant has enough real traffic for any class to reach a minimum.** The three named tenants have no cell near one even at the workflow level, and a class is a subset of a workflow.

Phase D can therefore be built cheaply, but on today's traffic it would show "Needs N more" in every cell. The plan below builds the cheap parts and defers the inline classifier until there is volume for it to serve.

### 10a.1 Where classification happens today

| Mechanism | Where | What it classifies | Runs? | Can it feed a Live column per class? |
|---|---|---|---|---|
| **Gateway workflow heuristic** | tas-llm-router `internal/server/server.go:1204` calls `workflow.Classify` (`internal/workflow/classifier.go:95`). Its result goes to the event's `workflow_inferred` (`pkg/aiqg/events/builder.go:759`) | The 6-value workflow enum, first match wins, any tool → `agentic` | **Yes, inline, on every request.** This is the only inline classification the gateway does | No. It is the workflow segment the page already has, not a workload class |
| **SDLC mode A tagger** | tas-llm-router `internal/sdlctag/sdlctag.go`, called inline at `server.go:1333` | Turn-start flags (booleans, counts) from `go-aiqg-workload.ExtractTurnStart`. Never a class or a turn act | Off by default, globally and per tenant. 1 ms budget (`sdlctag.go:43`), 4 KiB prompt cap (`:58`), trips off after 3 strikes | No, but it is **the precedent for an inline extractor**: budget, cap, panic recovery, trip switch, fail-open |
| **Seed class space** | aether-shared `go-aiqg-workload/seed.go:65-140`. Nine classes: `code.modification`, `code.discovery`, `code.execution`, `code.orchestration`, `extraction.structured`, `rag.qa`, `summarization`, `conversation`, `single_turn_qa` | Workload classes, all `Origin: seed`, `Status: proposed` (`seed.go:49`) | Called only by `workloadfit` (never run) and by `labelfit` for feature extraction | Yes, given a feature vector per event, which events do not carry (below) |
| **Labelling loop (`labelfit`)** | aiqg-dashboard-be `internal/labelfit/labelfit.go`. Learns a rule that reproduces an operator's named selection | Customer labels (`segment_kind=label`), not classes | Wired (`cmd/server/main.go:530`), but **0 labels and 0 learned fits in prod** (`aiqg.workload_label`, `aiqg.workload_label_fit`) | Only for label segments, and only once someone labels. A learned rule is never applied to traffic today (README: "No code in this repository reads a stored rule back") |
| **Fit worker (`workloadfit`)** | `internal/workloadfit/fit.go:62-147`. Seed-assigns imported Claude Code turns, writes the `imported_trace` tier | Classes, settled vantage, imported traces only | **Never.** See §10a.2 | No: imported tier only, single vendor |
| **SDLC labelling worker (mode C)** | `internal/sdlclabel/worker.go`, started at `cmd/server/main.go:1612` | Imported Claude Code turns on the SDLC axes (activity, turn act), with an LLM reviewer called through the tenant's own gateway | Yes, for TAS: 1,771 `sdlc_turn` rows | No. It uses a different taxonomy, covers imported sessions not gateway requests, and is itself gateway traffic (below) |

**What a stored event lets a classifier see.** `labelfit` builds its gateway `Observation` from token counts, finish reason and attribution only (`labelfit.go:195-210`). Events carry `tools_declared`, `tools_offered` (names, on some events), `schema_requested`, `scan_messages` and `token_accounting`. They carry **no** message count, conversation depth, system-prompt size, retrieval-marker count or called-tool list (TAS events, last 7 days, all `raw.data` keys). Running `SeedSpace().Assign` over today's events would read those absent features as zero. `single_turn_qa` requires `depth = 0`, `message_count ≤ 2` and `retrieval_markers = 0` (`seed.go:140`), so almost everything would land there, and wrongly. The design forbids reading "absent" as "zero" (`classes.go:117-123`). **So an async classifier over events that have already landed cannot be correct for most classes.** The gateway has to stamp the structural features first.

**What "gateway-side inline classification" would have to be.** The design already separates two vantages (`model-fit.md` §4.2, line 159): `inline` runs pre-route and exists for cohort matching and routing, and `settled` runs post-hoc and is used for **all measurement**. A Live column is measurement. BE-8's wording ("once gateway-side inline classification exists") conflates the two. What a Live column needs is:

- **Features stamped by the gateway in its deferred emit**, after the response is served (`internal/middleware/aiqg.go:358`, the same closure as the prompt-cache probe). This adds no request latency. The gateway already holds the decoded request and the response's tool calls there.
- **Classification off the request path**, by dashboard-be. This is the settled vantage: `proxy_live` evidence, because the source is gateway traffic (`model-fit.md` §4.4).

An inline classifier (pre-route `Space.Assign`) is needed only to make a class **selectable**: a cohort for shadow and experiments, or a matcher for route rules (§9.4). Even inline, the seed classes are only partly evaluable:

- The four coding classes use `FamilyMix`, which inline is computed from *offered* tools (`features.go:216-219, 291`). A coding agent offers the same tool set on every request, so inline cannot tell modification from discovery.
- `summarization` needs `in_out_ratio`, which is settled-only (`classes.go:124-126`).
- Only `extraction.structured`, `rag.qa`, `conversation` and `single_turn_qa` are fully evaluable inline.

**Latency and cost.**

| Path | Request latency | Run cost |
|---|---|---|
| Deferred stamping | none: it runs after the response is served | a few hundred bytes of JSON per event; `Extract` is a pure function |
| Settled classification in dashboard-be | none | at current volumes (≤600 real events per tenant per 30 days) negligible. BE-2's window read is already ≈2 s for 7 days on the largest tenant (§6.2) |
| Inline classifier | the retrieval-marker scan is linear in prompt size, so it needs a cap like sdlctag's 4 KiB. **No benchmark exists for `Extract` or `Assign`** (the only benchmarks are `BenchmarkExtractTurnBoundary` and `BenchmarkExtractActivity`), so the microsecond budget `model-fit.md` §4.8 requires is not yet measured | CPU on every request |
| LLM classifier per request | network round trip plus vendor latency | a model call per request |

The LLM-per-request option is rejected by design (`model-fit.md` §4.9): it is slower and costlier than the models being compared, and non-deterministic.

### 10a.2 The fit worker

- **Not running, and never has.** `workloadfit.Computer` has no caller outside `fit_test.go`. `cmd/server/main.go:526` mounts `GET /model-fit` and never builds the writer. No CronJob or Deployment runs it: the namespace holds only `aiqg-dashboard-be` (2/2) and `aiqg-dashboard-be-public` (1/1). Loki `{namespace="aiqg"} |~ "(?i)workloadfit|model_workload_fit|workload fit"` returns 0 lines over the last 28 days.
- **What it has written:** `aiqg.model_workload_fit` holds **0 rows** in every tier and for every tenant. `aiqg.workload_class` also holds 0 rows. `event_workload_class` and `outcome_signal` (`model-fit.md` §4.5) were never created.
- **What it could write today:** `aiqg.imported_trace` holds TAS (`65ea3247`) **140 `claude_code` traces, 63,776 turns** (2026-11-04..12-08), and the demo tenant (`a689c0b2`) 52 `claude_web` + 2 `claude_code` traces (1,990 turns, 2026-06-23). EV Motors has none.
- **Its limits once wired:** it writes `imported_trace` only (`fit.go:131, 143`). It classifies with `SeedSpace`, not learned rules (`fit.go:66-69`). It reads at most 1,000 traces per pass (`fit.go:70-73`). Its `WindowDays` is recorded but does not filter (`fit.go:43-46`).

### 10a.3 Real traffic per tenant

Timescale `aiqg.event_metrics`, queried 2026-12-08:

| Tenant | Real, 7 days | Real, 28 days | Largest (model, workflow) cell in 30 days | What the real traffic is |
|---|---|---|---|---|
| **EV Motors** `d3ea7d6d` | **3** | 627 | 214 | 621 of the 627 arrived on **2026-11-25** in one seeding burst over 7 models (one day). After that, 3 on 11-28 and 3 on 12-01. Separately: 136,710 simulated events, which never count as live |
| **Demo** `a689c0b2` | **8** | 12 | 5 | Verification probes: `p1-verify*`, `lab-phase-c-verify`, `aiqg-134-test`, `b4-test` |
| **TAS** `65ea3247` | **49** | 520 | 399 | 498 of the 520 are `aiqg-sdlc-mode-c`: our own SDLC reviewer, one model, 391 of them `classification_extraction`. The rest are `aiqg-dashboard-be` Ask calls |

Judged samples, real, in `aiqg.response_feedback` (`signal_type=judge`), 30 days / 7 days: EV Motors 110 / 0, TAS 68 / 7, demo 8 / 5.

**Against the page's minimums** (100 for cost, 200 for finished cleanly, 200 *judged*, per `(model, segment)`, 7-day default window, D8):

- **Workflow level.** No tenant has any cell above 100 in 7 days.
- **30-day window.** Only two cells reach the cost floor:
  - EV Motors' burst cell (214). It ages out of the window on 2026-12-25.
  - TAS's reviewer cell (399). It is a single model, so there is nothing to compare it with, and it is our own labelling job, not customer workload.
- **Class level.** A class splits a workflow, so its counts can only be lower. **No class would clear any minimum for any of the three tenants.** No tenant comes close on judged quality.

**Every class row would read "Needs N more".** That is honest and the page is built for it (§12, "Most cells will be empty for weeks"). But it means the inline classifier, the L-sized item, buys nothing visible until some tenant sends about 100 real requests per class per week.

**"A promoted class" cannot exist on the current path.** All nine seed classes are `proposed`, and promotion needs the separation test (`model-fit.md` §4.2). The randomised form of that test is an experiment whose cohort is the parent class, stratified by sub-class, so it needs class-selectable cohorts, which means inline classification. The observational form may rank splits but never settle one. **The phase D exit criterion is therefore split below:** a *seed* class shows a Live column (D1); a *promoted* class shows one (D3).

### 10a.4 Options

| # | Option | What to build | Repos | Size | Risk | What the page then shows |
|---|---|---|---|---|---|---|
| **O1** | **Wire the fit worker** (imported tier) | Construct `workloadfit.Computer` on a ticker for opted-in tenants. BE-2 accepts `segment_kind=workload_class` and reads `model_workload_fit` for its Imported block; Live stays null with a `tier_notes.live` reason. Add D5's 30-turn floor | aiqg-dashboard-be | **S** | Low. A Claude-only corpus read as a comparison: mitigated by the Imported chip, which "may not justify a switch" (§4.4) | Workloads tab lists seed classes for TAS with an **Imported** column (Claude Code turns per class, tokens, outcome rates with coverage). No Live column. The 501 goes away for tenants with traces |
| **O2** | **Stamp features in the deferred emit; classify in BE-2 at read time** | Router: build a structural `Observation` (message count, depth, offered and called tools, schema, retrieval-marker count, system-prompt bucket, cache tokens) and stamp `workload.Features` plus `ExtractorVersion` on the response event, in the deferred closure, **settled vantage**. aether-shared: a stable JSON shape for `Features`, plus a round-trip test. dashboard-be: BE-2's window read assigns `SeedSpace` per event and groups by `(class_id, class_space_version)`, with the existing exclusions and minimums. **No new table** | tas-llm-router, aether-shared, aiqg-dashboard-be | **M** (router S, shared S, be M) | Low. Zero request latency. **Forward-only:** events before the deploy have no features and are shown as "not classified", never guessed. Payload bytes per event grow. Inline and settled must never be mixed (`features.go` `Vantage`) | A **Live column per seed class**, chipped "Seed prior, not tested on your traffic" (§4.3), per-figure `needed`. On today's traffic: every cell below its minimum. Actions disabled with `cohort_expressible: false` ("a class cannot be selected by a cohort yet") |
| **O3** | **Async classify worker → `proxy_live` fit rows** (`model-fit.md` §4.5/§4.8 as designed) | O2's stamping, plus migrations for `event_workload_class` and the `proxy_live` writer, and a classify worker. Run it **in-process on an hourly ticker** like the verbosity refresh, not as the separate deployment §4.8 proposes; that can wait for real volume | as O2 | **M–L** | Medium. A new hypertable and a second copy of the class assignment that must stay in step with BE-2 | Same as O2, plus persisted rows that `CheaperModelAvailable` (P2) and `GET /model-fit` can read without a window scan |
| **O4** | **Reuse the labelling-loop classifier** for `segment_kind=label` | Apply each label's latest learned rule (`workload_label_fit`) to events in BE-2's window. Learned rules mostly test attribution (`Local`: source app, agent, model), which stored events already carry, so this works without O2 for attribution rules | aiqg-dashboard-be | **S–M** | Low technically. **No value until a tenant labels: 0 labels in prod.** A rule that restates the filter (`RestatesFilter`) is the common case and must not be presented as discovery | A **Live column per customer label**, chip `Your label` with the learner's precision/recall. Not a workload class |
| **O5** | **Inline classifier + `workload_class` matcher** | Router: pre-route `Extract` + `Assign` over a cached compiled class space, with an `sdlctag`-style budget, cap, trip switch and off-by-default flag; a benchmark guarding the budget. go-aiqg-matcher: a `workload_class` field. dashboard-be: cohort validation, then the separation test (P4) | tas-llm-router, aether-shared, aiqg-dashboard-be | **L** | Medium–high. It is on the hot path. Inline and settled disagree by construction for coding classes and `summarization` (§10a.1), so cohorts are populated by one definition and judged by another unless `classdrift` watches it | Shadow, experiment and rule-draft actions on class segments; after a separation test, a **promoted** class |
| — | Mode C (SDLC) labeller | — | — | — | — | Not an option: different taxonomy, imported sessions only, LLM in the loop. Its own calls are most of TAS's "real" gateway traffic |

### 10a.5 Recommendation

Build the cheap measurement path now and the inline classifier only when volume exists. Rename the exit criterion so it can be met.

| Phase | Ships | Options | Size | Ends when |
|---|---|---|---|---|
| **D0** | Wire the fit worker; class segments in BE-2 with the Imported tier; UI drops the "not available yet" state for classes on tenants with traces | O1 | **S** | `model_workload_fit` holds `imported_trace` rows for TAS, and `/lab/models?segment_kind=workload_class` shows an Imported column for at least one seed class |
| **D1** | Gateway stamps settled features in the deferred emit; BE-2 classifies at read time; label segments use their learned rules | O2 + O4 | **M** (+ S–M) | **A seed class shows a Live column** (most likely reading "Needs N more"), chipped as a prior. A tenant's labelled segment shows a Live column the day it is labelled |
| **D2** | Persist `proxy_live` fit rows when a reader other than this page needs them (P2 `CheaperModelAvailable`) | O3 | **M** | `GET /model-fit` returns `proxy_live` rows that match BE-2's figures for the same window |
| **D3** | Inline classifier for the four inline-evaluable classes, the `workload_class` matcher, then the separation test. **Gate: one tenant with ≥100 real requests per class per week**, which none has on 2026-12-08 | O5 | **L** | **A promoted class shows a Live column**, and its actions are enabled |

Why this order:

- **D0 is a half-day of wiring.** It makes §9.6 stop being a mystery and exercises the class path on real (imported) data.
- **D1 answers BE-8's actual need.** It meets it without touching the request path, by the design's own rule that the settled vantage does measurement (`model-fit.md` line 159).
- **D3 is the only L item.** Its value (actions, promotion) needs volume that does not exist. Building it now would put a hot-path change in front of zero cells that could use it.

Changes this implies elsewhere:

- **BE-8** should read: "Fill the `proxy_live` tier from settled classification of gateway events (D1/D2). Inline classification (D3) is required only to select a class in a cohort or rule."
- **§10's phase D row** is replaced by D0–D3 above.
- **§9.4 stands.** A class segment is `cohort_expressible: false` until D3.

**What remains unknown.**

- `Extract`'s and `Assign`'s cost per request is unmeasured. A benchmark is a D3 prerequisite.
- How much payload growth O2 costs per event depends on the tool-name set. It should be measured on the first deploy.
- EV Motors' 2026-11-25 burst was real gateway traffic but generated. Whether it should count as "real" for a demo is a product call this section does not make.

### 10a.6 D0 and D1 as built (2026-12-08, not yet deployed)

PRs: aether-shared#173 (the `go-aiqg-workload` wire shape), tas-llm-router#303, aiqg-dashboard-be#386, aiqg-ui#321. Deploy order: aether-shared merged first (both services build from the sibling checkout, there are no module tags), then dashboard-be, then the router, then the UI. Dashboard-be before the router is preferred, so the first stamped events have a reader; either order is safe, because an event without features is counted as not classified and an unknown field is stored verbatim in `raw`.

**D0 (aiqg-dashboard-be).**
- `internal/workloadfit/worker.go` runs in-process on a ticker. `WORKLOAD_FIT_ENABLED` is on unless set to `false`; `WORKLOAD_FIT_INTERVAL` defaults to `1h` (floor 5m); `WORKLOAD_FIT_MAX_TRACES` defaults to 1000.
- Each pass seeds every tenant's `aiqg.workload_class` from `SeedSpace()` once per process (`ON CONFLICT DO NOTHING`, so a tested or retired class keeps its state). For each tenant with imported traces it then rebuilds the `imported_trace` tier, unless the corpus is unchanged (trace count and newest `imported_at`) and the last pass is under 24 hours old. Within `FitStaleAfter` (48 h) either way.
- Bounded: 25 traces a page, hydrated through the blob store as every other reader does; 5 minutes per tenant; panics recovered. `Replace` is a single transaction, so a pass is idempotent and two replicas converge.
- Log line `workload fit computed` (tenant_id, evidence_tier, rows, traces, traces_in_corpus, turns, skipped_traces, class_space_version, took). Metrics `aiqg_workload_fit_passes_total{outcome}`, `aiqg_workload_fit_rows{tenant_id}`, `aiqg_workload_fit_last_success_timestamp_seconds`, `aiqg_workload_fit_pass_duration_seconds`.

**D1 (tas-llm-router + aether-shared + aiqg-dashboard-be + aiqg-ui).**
- **Wire shape** (`go-aiqg-workload/event.go`, `wire_version` `ef-1`): the settled `Features` vector flattened (`extractor_version` `fx-1`, `vantage` `settled`, message count, depth, system-prompt bucket, retrieval markers, family mix, tokens, finish, schema, streaming, multimodal, retried), plus `offered_tool_count`, `called_tool_count`, `called_tools` (names only, sorted, deduplicated, at most 32 of at most 64 bytes), `offered_families`, `tool_results` and `scan_capped`. Never text. `ClassifyEvent` refuses a non-settled vector or another extractor version rather than guessing.
- **Gateway** (`internal/workloadfx`): the request path only copies the message slice and offered tool names. The vector is built in the deferred emit after the response is served, under a 2 ms budget with sdlctag's strike-and-trip rule and a 64 KiB scan cap. It is stamped on the response event as `data.workload_features`. Default on; `AIQG_WORKLOAD_FEATURES_ENABLED=false` turns it off. Metrics: `aiqg_workload_features_total{outcome}`, `aiqg_workload_features_duration_seconds`, `aiqg_workload_features_tripped`.
- **Measured cost** (answers the first "unknown" above): `Build` ≈ 6 µs per request (`BenchmarkBuild` 5.8 µs/op), off the request path; about 620 bytes of JSON per coding-agent event. The retrieval-marker regexp was 6.4 ms over 64 KiB of prose and 28 ms over colon-dense text, which would have tripped the budget. It is now a colon-anchored scan that is equivalent to the regexp (20,000-case randomized test, one documented divergence past ~40 whitespace characters): ≈ 6 µs and 0.27 ms.
- **Read time** (`internal/handlers/model_selection_class.go`): `segment_kind=workload_class` classifies each live event's features with the seed space, per window, and serves the class's Live tier with the page's minimums (`needed` below them). `gating_tier` is `none`, `segment.live_is_prior` is true and `cohort_expressible` is false, so shadow, experiment and rule actions stay disabled. Events without usable features are counted in `segment.not_classified` (by reason) and never guessed. Judged figures are not shown per class, because judge scores are keyed by workflow. The Imported tier comes from `model_workload_fit` (`imported_trace` rows only) with D5's 30-turn floor and `justifies_switch: false`. The two are never mixed.
- **UI** (`/lab/models` ▸ Workloads by ▸ Workload classes): a class picker, the class band (early-estimate note, not-classified count, "class actions arrive later"), and a per-model table with separate Live and Imported columns, each with its chip and "Needs N more".
- **Not built:** label segments (O4) still answer 501. D2 and D3 are unchanged.

**What the page will show once deployed** (read-only dry run of the fit computer against live imported traces, nothing written, 2026-12-08):

- **TAS** (140 traces, 41,688 assistant turns):
  - Imported rows above the 30-turn floor for `code.execution`, `code.discovery`, `code.modification`, `code.orchestration` (opus-5-5, opus-5, sonnet-5-5, some fable-5-2) and `summarization` (opus-5-5, 82).
  - About 23,000 turns match no seed class.
- **Demo tenant** (54 traces, 287 turns):
  - `code.execution` 61 and `code.discovery` 33 pass the floor.
  - `code.modification` 28 reads "needs 2 more".
- **EV Motors:** no imported traces, so no Imported column.
- **Live column, every tenant:** empty until the router deploys. Every live request in the window is "not classified" (7 days: TAS 51, demo 8, EV Motors 19).
- **After the router deploys:** EV Motors' hourly demo scheduler (about 8 requests an hour over 5 models, aiqg-dashboard-be#380) is the first live class evidence. At that rate a model reaches the 100-request cost floor in about three days of a 7-day window.

### 10a.7 "Why?" on workload-class rows (2026-12-13)

Each row of the class table ("Models seen in this class") has a "Why?", which opens Home's answer panel in a row directly under it, as the workflow rows do.

**Subject.** The existing `model_selection` subject, with a third segment kind rather than a new subject kind:

```json
{"kind": "model_selection", "segment_kind": "workload_class", "segment": "code.modification",
 "provider": "anthropic", "model": "claude-haiku-4-5", "days": 7}
```

A new kind would have needed its own offer, its own tool and its own visibility rule, and all three would have been copies: a class row is a comparison row with a different evidence shape. So it rides on everything the workflow rows already have: `offers.model_selection` on `GET /ask`, Lab access (`lab_access.go`), the `model_selection` tool a pin re-runs, and the Ask budget, which is checked before any class is read.

- `segment` is a class id and is required (the page's `""`, meaning "the busiest class", is not a row anyone pressed). `pack` is refused. An empty or over-long segment is 400 `invalid_subject`.
- The evidence is the class comparison `GET /lab/model-selection?segment_kind=workload_class` serves (`LabModelSelectionHandlers.Comparison` → `workloadClass`), narrowed to the model's row. Nothing on the page is sent as a figure.
- **404 `subject_not_found`**, with one body for every case, so a "Why?" never confirms that a class or model exists: no Lab access, Lab not configured, an id that is not a class in the seed space, a model that is not in this tenant's class comparison, and the wrong provider. The tool takes no tenant, so another tenant's class models are unreachable, including when the model calls the tool itself (tested with a model and an imported cell that exist only in a second tenant).

**Seed evidence** (the first "How we know" card), in four tiers that are never combined:

| Tier | Rows |
|---|---|
| (none) | group and fit reasons; price |
| `live (early estimate)` | requests, cost per 1,000 requests, finished cleanly, median latency, each with n, minimum, enough and needed; the same-tier comparison with today's model. Judged quality is present with no value and no `needed`, and says why: judged scores are keyed by workflow, so more samples would never produce one |
| `imported` | turns, with the 30-turn floor; above it, cost per 1,000 requests at the model's price and each outcome signal with its rate, n and coverage; source, class-space and extractor versions, update time, staleness; "supporting evidence only, never a reason to switch" |
| `classifier` | the class (label, description, origin, status, class space, and whether it is a seed prior or measured); one "assigned when" row per rule in the class, in the rule's own words with its confidence; how assignment works (structural `workload_features` only, never text; a request without usable features is never guessed into a class); live requests in this class; live requests with features across every class; live requests not classified, by reason; the share of live requests that carried features ("the live tier speaks only for these"); imported turns in the class, all models |

The notes say the gating tier is `none`, that nothing on a class gates a routing decision, and carry the page's own Live and Imported tier notes (including the truncation note when a window held more events than one read takes). Shadow reads "Shadow comparisons need an experiment cohort that selects the class, which arrives later"; there is no simulated tier.

**UI.** `CandidateWhyProvider` now wraps the class comparison card; `candidateWhy` returns a value for `workload_class` segments, naming the class id from the response (so the busiest-class default resolves to an id). The button is hidden where Ask is off, the allowance is used up, another organization is active, or `offers.model_selection` is false, exactly as elsewhere. The question reads "What does the evidence say about *model* for the *class* workload class over the last *N* days?".

**Not covered.** As on the workflow rows, today's model (the incumbent card) has no "Why?"; a candidate row does. A class can still not be selected by a cohort or rule (D3), so the answer can motivate an experiment only once D3 exists.


---

## 11. Open decisions, each with a recommendation

| # | Decision | Options | Recommendation |
|---|---|---|---|
| D1 | Compose in the browser (phase A) or on the server (BE-2)? | UI joins five reads / one endpoint | **Ship A on existing reads, then BE-2.** The server should own the "no cross-tier delta, no value below minimum" rules once there is a shadow tier to join, so the UI cannot get them wrong. |
| D2 | When a candidate has no measured verbosity, show a list-price cost labelled as an assumption? | `model-fit.md` §4.6 allows it, labelled / show nothing | **Show nothing** ("needs shadow data"). Output is most of the bill, and the whole point of the page is that per-token price misleads. A labelled guess still gets read as a number. |
| D3 | Who may start a shadow comparison? | any Lab user / admin only | **Any Lab user, server-gated (BE-7), with the spend estimate in the confirm.** Shadow never changes what users see; its risk is money, which the dialog states. Going live stays behind the existing confirm. |
| D4 | How to select a locale for shadow and rules before a labels matcher exists | `customer_header_match` on `TAS-Labels` / a new `labels` matcher in `go-aiqg-matcher` | **Add a `labels` matcher** (`{key, values[]}`) (M, aether-shared + router + be validation). The header regex works but is brittle, holds only one header, and would be the only matcher a user can mistype into silently matching nothing. Until then, disable locale actions with the reason. **Built 2026-12-11** (aether-shared#178, tas-llm-router#308, aiqg-dashboard-be#398, aiqg-ui#328) for cohorts, with groups stored as explicit member locales resolved at create time (§9.4). Route rules still cannot select a locale. |
| D5 | A minimum for imported-tier rates | none (today) / 30 turns | **30 turns per cell, with coverage always shown.** It matches the verdict's per-arm minimum and stops a three-turn 100% rate. |
| D6 | Change the verdict's quality ladder and tie handling, or only this page? | page only / also `verdict.go` | **Both, in order.** BE-3 now (report wins, ties and losses; test decided pairs); then a separate verdict PR that stops counting a tie as half a win. A verdict change alters `promote` outcomes for running experiments, so it needs its own review. **Done:** BE-3 in aiqg-dashboard-be#370; the verdict in AIQG-136 (aiqg-dashboard-be#372). |
| D7 | Show candidates the segment cannot use? | hide / list with reason | **List, collapsed, with the reason.** Hiding a model makes "we only have three vendors" indistinguishable from "two cannot do tool calls". |
| D8 | Default window | 7 / 30 days | **7 days, switchable to 30**, matching `verbosity.go`'s documented default. Do not widen it to make the table look full (routing-measurements memo, finding 3). |
| D9 | Where a rule draft lives | Govern ▸ Policies routing tab / Lab ▸ Rules | **Govern.** The thing being changed is a route rule, and Lab ▸ Rules is about target tolerances, not routing (`model-fit-ui.md` §6 Q4 reaches the same answer). |
| D10 | Include the localization pack's regional models at all, since none can be called | include as "Simulation only" / omit | **Include, in their own group.** The guide asks for the pack's real models, and seeing them is the argument for adding one by ConfigMap (R6). They carry no actions. |
| D11 | Sort order | by cost / by evidence then cost | **Evidence first, then cost per request.** Sorting a candidate with 5 requests above one with 400 because its unproven figure is lower would reward thin data. |

---

## 12. Risks

- **A simulated or prior figure read as a measurement.** Mitigated by the tier chip on every number, the segment's grouping chip, no cross-tier arithmetic, and BE-1. The page cannot be trusted at all until BE-1 ships (§9.1).
- **"No difference we can detect" read as "equal".** The copy always adds the n and the n needed for a gap.
- **Shadow spend surprises.** The confirm shows a daily estimate. The experiment's `shadow_eval_pct` caps it. Tenants with only BYOK keys and no stored key are refused, not billed to the gateway key (`judge.go:230, 343`). #184 is still open for the remaining accounting, so the dialog names whose key pays.
- **The grader shares a family with a candidate.** Self-judged rows are excluded from the judged score (`quality.go:200`). Pairwise shadow on a Claude candidate is graded by the Claude grader. Show "graded by <judge_model>" on shadow lines.
- **The catalogue changes under a running comparison.** A model removed by ConfigMap keeps its existing evidence rows, marked "no longer in your gateway", with actions removed.
- **Most cells will be empty for weeks.** That is the honest state (routing-measurements memo). The phase A exit criterion is about labelling, not about filling the table.
- **The route rule is drafted but never enabled.** Covered by the draft copy in §6.3. (The second half of this risk, a chain that does not fail over because route-rule execution was off, closed when AIQG-134 went on for every tenant on 2026-12-07.)

---

## 13. Related

[`model-fit.md`](./model-fit.md) · [`model-fit-ui.md`](./model-fit-ui.md) · [`routing-decision.md`](./routing-decision.md) §5.4 · [`route-rule.md`](./route-rule.md) · [`provider-credentials.md`](./provider-credentials.md) §11 · [`routing-measurements.md`](./routing-measurements.md) · [`experiment.md`](./experiment.md) · [`response-feedback.md`](./response-feedback.md) · `aiqg-ui/docs/DESIGN-GUIDE.md` §3 "The Lab", §4, §9 "Lab", §12 · `AIQG_UI_REFRESH_PLAN.md` §4a · mockup: `model-selection-lab.mockup.html` (kept outside the repo; published separately)
