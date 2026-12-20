# Content message (`tas.aiqg.content.v1`)

Schema `aiqg.content.v1`. Plan #24 item 1b (`AIQG_BUSINESS_FUNCTION_MODELS_PLAN.md`, decision D2).

## Why it exists

The events on `tas.aiqg.events.v1` carry no prompt or response text, deliberately, so nothing that reads them can run a text check. A labeling model's checks (glossary adherence, format preservation, a judge) need the text. This topic carries it, for the exchanges a model selects and no others, so the checks run in a separate worker and the gateway stays a proxy.

| | |
|---|---|
| Producer | tas-llm-router, `pkg/aiqg/content` (called from `internal/server/content_publish.go`, beside the LLM-as-judge hook) |
| Consumer | aiqg-dashboard-be `cmd/label-worker`, consumer group `aiqg-label-worker` |
| Key | `response_event_id`, the id the response event carries and `/feedback` joins on |
| Partitions / retention | 6 / 72 hours (`k8s-shared-infrastructure/kafka-topics-job.yaml`) |
| Delivery | At most once from the gateway (async, leader ack, drop when the buffer is full); at least once in the worker (commit after signals are written) |

## Selection

The gateway publishes a completed response only when all of these hold:

- its `use_case` label (from `TAS-Labels`) starts with one of `AIQG_CONTENT_USE_CASE_PREFIXES` (v1: `loc.`);
- it is AIQG-attributed (a token with a tenant) and has a response event id;
- the output is not empty, and a streamed response finished rather than dying mid-stream.

The topic is off unless both `AIQG_CONTENT_TOPIC` and a prefix are set. Track B replaces the prefix list with each labeling model's Source definition.

## Fields

| Field | Type | Notes |
|---|---|---|
| `schema` | string | Always `aiqg.content.v1`. The worker skips any other value. |
| `response_event_id` | string | Required. |
| `tenant_id` | string | Required. |
| `aiqg_account_id`, `source_app` | string | From the token. |
| `vendor`, `model` | string | From the routing snapshot, the same source as the response event's `model`, so rows join to `aiqg.event_metrics`. |
| `labels` | object | The request's `TAS-Labels`, verbatim. |
| `flow_id` | string, optional | The response event's effective workflow id: `TAS-Flow-Id`, else the traceparent trace id, else the linked or anchor flow. The same value the response event carries. Absent when the request has no flow. Added for Plan #24 1e (the translation judge excludes every vendor seen under it). |
| `system` | string | Every system message, joined with newlines. |
| `last_user` | string | The last user message. The worker extracts the source segment from it with the model's prompt templates (D3); the gateway never interprets it. |
| `output` | string | The assistant text, as the caller received it. |
| `finish_reason` | string | As the vendor reported it. |
| `streamed` | bool | |
| `truncated` | string[] | Fields cut to the gateway's cap (default 32 KiB each). A check reading one must abstain. |
| `occurred_at` | RFC 3339 | When the gateway finished the response. |

## Privacy

This is customer text on Kafka, which nothing else in AIQG puts there. The text is what the vendor received: inbound redaction, when enabled, has been applied. With redaction off (the production default since it became log-only) it is the text as sent, the same text the LLM-as-judge already forwards to the judge model. Mitigations: selection by use case, 72-hour retention, one consumer group, and the worker keeps text only for units a model samples for audit. The shared Kafka cluster has no ACLs today, so "readable only by the worker" is a convention until it does.

## Metrics

- Gateway: `aiqg_content_publish_total{outcome}` — `queued`, `dropped_full` (alert on this), `send_error`, `not_selected`, `not_attributed`, `no_event_id`, `empty`, `stream_error`.
- Worker: `aiqg_label_worker_units_total{outcome}`, `aiqg_label_worker_lag_messages`, `aiqg_label_worker_end_to_end_seconds`, `aiqg_label_worker_retries_total`, `aiqg_label_worker_proposer_runs_total{proposer}`.
