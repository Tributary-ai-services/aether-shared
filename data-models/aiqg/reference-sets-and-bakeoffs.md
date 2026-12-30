# Reference sets and bake-offs

Plan #24 items 3a–3d (`AIQG_BUSINESS_FUNCTION_MODELS_PLAN.md`). Owner: aiqg-dashboard-be (`internal/refset`, `internal/bakeoff`; migrations 091–094).

## Why they exist

Live traffic tells a tenant how the model it already uses performs. It cannot say whether a different model would be better, because that model never saw the traffic. A **bake-off** answers that question on the tenant's own approved human translations (its **reference set**): every candidate model translates the same segments, and each output is scored against the human reference. The result is a third evidence column on the Locales scoreboard, beside live and simulated, and is never blended with either.

## Reference sets (3a)

A reference set is an immutable import of approved human translations: CSV (the 13-column header below), TMX 1.4 or XLIFF 1.2/2.x.

| | |
|---|---|
| Text | object storage only, `refsets/<tenant>/<set>.jsonl` on the imports bucket (`IMPORT_BLOB_BUCKET`, its own scoped key). Postgres keeps hashes and metadata. Without object storage the routes answer 503: text never falls back to Postgres |
| Identity | `content_hash` over every segment; a set never changes after import (delete and re-import instead) |
| Raw MT | refused. `translation_origin` is `human` or `post_edited_mt`, and a post-edited row must name its `mt_engine` |
| Limits | 8 MiB, 5,000 segments, 8,000 characters per segment |

CSV columns: `segment_id, source_locale, target_locale, content_type, risk, source_text, target_text, translation_origin, mt_engine, source_doc, source_version, approved_on, notes`. Required: `target_locale`, `source_text`, `target_text`, and `content_type` unless the import gives a default.

### Splits

Every segment lands in exactly one split, chosen from `sha256(tenant ‖ source_hash ‖ target_locale) mod 100`: **eval** below 65, **calibration** below 80, otherwise **holdout**. The split depends only on the text, so the same segment is in the same split in every set the tenant imports. A bake-off reads the eval split only; 3c calibrates the judge on the calibration split; holdout is never read. A cell needs **50 eval segments** (`refset.MinEvalPerCell`) before the scoreboard shows its bake-off figure.

### Tables

`aiqg.loc_reference_set` (id, tenant_id, name unique per tenant case-insensitively, description, format, file_name, content_hash, blob_key, segment_count, created_at, created_by) and `aiqg.loc_reference_segment` (set_id, ordinal, tenant_id, segment_key, source/target locale, content_type, risk, split, source/target hash and character counts, translation_origin, mt_engine, source_doc, source_version, approved_on, notes).

## Bake-off runs (3b)

A run names one reference set, the cells to test, up to 6 candidate models, a segment count per cell (default 50, at most 200), whether to judge, the **policy bundle** whose provider allowlist every call must obey, and a **budget cap** in USD.

### Every call goes through the gateway

The runner never calls a vendor. Each candidate translation and each judge call is `POST /internal/aiqg/eval/complete` on the AIQG gateway, with purpose `bakeoff_candidate` or `bakeoff_judge`, the `run_id`, and the bundle's `providers` policy. So each call:

- uses the tenant's own provider key when it has one (BYOK);
- is refused (`403 provider_not_allowed`, recorded as `refused`) when the bundle's allowlist or the gateway's China default-deny forbids every route;
- is metered on `aiqg_unbilled_spend_usd_total{path="bakeoff"}` and labelled `evidence_tier=bakeoff`, so it is never production traffic.

The bundle's `providers` block is copied into the run when it is created, so editing the bundle later does not change a run already queued.

### The prompt

`loc-bakeoff-v1`: a system message (translate exactly, keep placeholders, tags, numbers and product names, reply with the translation only) and a user message in the shape the Training & Localization label model's template recognises (`Translate the following <content type> from <source> into <target>.`), with the tenant's glossary terms that occur in the segment. Results under different prompt versions are different experiments.

### Scoring

| Figure | How |
|---|---|
| chrF | `chrf@1` against the human reference (bake-off only: live traffic has no reference) |
| Format, glossary | `format@1`, `glossary@1`, as the label worker runs them |
| Judge | the label worker's translation judge, rubric `loc-v1`, never from the candidate's own vendor. Candidates from different vendors may be judged by different models, so each result records `judge_model` |

### Budget

Before a run is created, `POST /loc/bakeoffs/estimate` prices the **worst case** of every call from the gateway's price list (`/v1/pricing`): the prompt at one token per byte plus framing, the full output budget (`min(max(2 × source bytes + 64, 256), 2048)` tokens), and the judge at the dearest configured judge's price. A model the price list cannot price is refused (`422 model_unpriced`); a free model (Ollama) costs 0.

While it runs, the runner reserves each call's worst case before sending it and releases the reservation to the call's actual cost when it returns. It stops (`stopped_budget`) when spent plus reservations plus the next call's worst case would pass the cap, so a run never spends past its cap even with calls in flight.

### Lifecycle

`queued → running → done | stopped_budget | failed | cancelled`. One runner per process claims the oldest queued run (`FOR UPDATE SKIP LOCKED`) and sends heartbeats; a running run with no heartbeat for 3 minutes is taken over, and it resumes from the results already written (a result is keyed by `(run_id, model, ordinal)`). A run fails if its reference set was deleted or changed (`set_content_hash`).

### Tables

`aiqg.loc_bakeoff_run` (spec, `providers` snapshot, prompt_version, budget/estimate/spent, total/completed, status and reason, timestamps, heartbeat) and `aiqg.loc_bakeoff_result` (per model and segment: status ok/error/refused, vendor, output hash and length, truncated, `blob_key` of the output text in object storage, chrF, format, glossary, judge score/model/vendor/skip reason/errors, tokens, cost, latency).

## The scoreboard's bakeoff tier

The hourly cell-quality job (`aiqg.model_cell_quality`, 1f) adds a `bakeoff` row per (tenant, model, cell) from that cell's **latest finished run** (`done` or `stopped_budget`) under the label model, in both windows: a bake-off is a fixed experiment, not a window of traffic. The row carries `n` (scored outputs), `chrf_n`/`chrf_mean` (new in migration 092, bake-off rows only), and the judge, glossary and format figures. Lab ▸ Model selection's Locales view shows it as its own `bakeoff` column (`estimate: false`), with chrF omitted below 50.

## Judge calibration (3c)

Before the judge's figures are trusted in a locale, a **calibration run** (a run of `kind: calibration`, migration 093) shows it that locale's calibration-split segments five ways: the approved human translation (`reference`, which it should accept) and four deterministic corruptions it should catch: `corrupt_number` (a number changed), `corrupt_drop` (last 40% of the words removed), `corrupt_swap` (another segment's translation), `corrupt_untranslated` (the source). A variant that does not apply to a segment is skipped. No candidate model is called; the outputs are judged with vendor `human`, so no judge is excluded.

Verdicts come from the judge's error **severities**, not its score (loc-v1's score is a penalty per source word, so one major error dents a long segment less than a short one): **accepted** = no major or critical error, **detected** = at least one.

| Status | Rule |
|---|---|
| passed | ≥ 20 references and ≥ 20 corruptions, acceptance ≥ 80 % and detection ≥ 80 % |
| failed | the minimums met, either rate below 80 %; the reason names the miss |
| insufficient | below the minimums |

A locale's status is its latest finished calibration run that covered it. In a **failed** locale the Locales scoreboard withholds every tier's judged figure (`value` removed, `withheld` = the reason, note `judge_withheld_calibration`), and 2a's cell floors leave the judged figure out of the pool (an unreadable calibration drops every judged figure from the floors). Calibration runs never feed the bakeoff tier.

## COMET (3d)

COMET (`Unbabel/wmt22-comet-da`, Apache-2.0) is a learned reference-based score shown **beside chrF, never instead of it**, and **never for Haitian Creole or Inuktitut** (`ht`, `iu`), which its training data barely covers (decision D7).

- Self-hosted on CPU: `services/comet-scorer` in aiqg-dashboard-be, Deployment `aiqg/comet-scorer` at **replicas 0** (the model is ~2.3 GB, ~3–4 GiB resident). Scale it to 1 for a run. It runs in the cluster, so no text leaves it; the cloud-GPU path waits on the customer's consent.
- After a run's calls (also after a budget stop: it costs nothing), the runner scores the ok results in batches of 32. Each result has `comet` or `comet_skip`: `locale_excluded`, `comet_unavailable` (scaled to zero or loading; asked once per run), `comet_failed`, `no_output_text`, `comet_not_configured`. It never fails a run.
- Migration 094 adds `comet`/`comet_skip` to results and `comet_n`/`comet_mean` to `model_cell_quality`; the scoreboard's bakeoff column carries a `comet` figure (minimum 50), absent for ht/iu.

## API (aiqg-dashboard-be)

| Route | Who | |
|---|---|---|
| `GET /api/v1/loc/reference-sets` | org members | sets, coverage by cell, columns, limits |
| `POST /api/v1/loc/reference-sets/import` | org owners and admins | `dry_run` previews; audited `loc.refset.import` |
| `GET /api/v1/loc/reference-sets/:id[?include_text=true]` | org members | |
| `DELETE /api/v1/loc/reference-sets/:id` | org owners and admins | audited `loc.refset.delete`; removes the text |
| `GET /api/v1/loc/bakeoffs` | org members | runs, judges configured, limits |
| `POST /api/v1/loc/bakeoffs/estimate` | org owners and admins | the plan and its worst-case cost; writes nothing |
| `POST /api/v1/loc/bakeoffs` | org owners and admins | queues a run; audited `loc.bakeoff.create` |
| `GET /api/v1/loc/bakeoffs/:id` | org members | the run and its figures by model and cell |
| `GET /api/v1/loc/bakeoffs/:id/results[?model=&cell=&include_text=true]` | org members | per-segment results; text needs a filter (500 rows at most) |
| `POST /api/v1/loc/bakeoffs/:id/cancel` | org owners and admins | audited `loc.bakeoff.cancel`; 409 once finished |
| `GET /api/v1/loc/judge-calibration` | org members | each locale's latest judge calibration, thresholds, variants |

Bake-offs are on only where `BAKEOFF_GATEWAY_URL`, `INTERNAL_AUTH_TOKEN`, the price list and reference sets are all configured (the internal deployment); elsewhere the routes answer `503 bakeoffs_unavailable`. `BAKEOFF_JUDGE_MODELS` lists the judges (`vendor:model`, comma-separated); empty means outputs are scored without a judge (and calibration is refused). `BAKEOFF_COMET_URL` is the in-cluster scorer; empty records `comet_not_configured`. A calibration run is `POST /loc/bakeoffs` with `"kind":"calibration"` and no candidates.
