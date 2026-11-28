# Design

## Evidence and boundaries

Baseline is the freshly fetched `origin/main` used to create the proposal branch; the Verification section (verification.md) records the exact SHA. `Decisions.request_locked/4` creates the request, blocks the task, records its event and enqueues decision-policy work in one transaction. `answer_locked/5` captures the canonical answer/message/event/wake atomically. `DecisionPolicy.apply_transaction/2` retains an evaluation ledger with `answered` or `escalated` outcomes. These are capture seams, not invitations to send HTTP under source locks.

`Delivery.Polling.commit_observation/2` and `WorkflowMonitor.record_result/4` fence canonical PR/default-branch workflow observations. The transport must consume only accepted observations, never inbound webhook bodies or an unfenced GitHub response. `Coordinator` currently exposes decision-only attention/handling; it does not provide a canonical missed-cadence alarm.

The #186 proposal in `add-coordinator-inbox-triage/design.md`, sections 5–7, requires one public-ID escalation per Message ID, zero routine coordinator events, source-first lock ordering, and fencing any generic #156 wake before channel migration. Do not implement a generic “all unread DMs” producer that violates this contract. Optional blockers/claim-expiry notifications also need exact canonical occurrences and channel ownership; this change does not infer blockers from note text or acquire a second wake owner.

## 1. Configuration and rollout

Proposed operator inputs: `AGENTBOARD_OUTBOUND_WEBHOOKS_ENABLED=false`, `AGENTBOARD_OUTBOUND_WEBHOOKS_PAUSED=true`, and `AGENTBOARD_OUTBOUND_WEBHOOK_TARGETS_FILE`. The last points to a bounded JSON manifest of at most eight targets, each containing a stable public `id`, HTTPS `url`, event allowlist, `key_id`, and `secret_file`. A separate `AGENTBOARD_OUTBOUND_WEBHOOK_SECRETS_DIR` names the one trusted key root; every `secret_file` must be a path under it. No key bytes are accepted inline. The existing `AGENTBOARD_WORKFLOW_WEBHOOK_SECRET_FILE` remains inbound-only and is never reused implicitly.

Effective capture requires board enablement and a valid subscribed target. Dispatch additionally requires an unpaused board, matching target revision and usable mounted secret. Off captures nothing and never backfills historical transitions. A dispatch pause retains pending work and stops new claim admission; an already admitted HTTP attempt may finish. Pause is not an atomic revocation of bytes already sent. Resume sends eligible retained deliveries, subject to age/attempt bounds. A global disable stops new capture and dispatch while preserving ledger/history.

Load a validated target revision before capture; record only target ID and a revision digest in the ledger, never secret paths or credential-bearing URLs. A changed URL, key identity or subscription manifest produces a new revision. Old pending deliveries park as `configuration_changed` until an authorized exact-ID replay binds them to the approved new revision; they never silently follow an edited destination. Secret rotation with the same key ID is forbidden; changing key material requires a new key ID/revision. Reject malformed manifests, duplicate IDs, unknown event names and unsafe destinations with reason codes; never log manifest contents.

The first release uses operator file configuration and captain-only readiness plus captain replay controls. Secret creation/admin provisioning UX from #138 is a separate follow-up; do not invent a CLI that returns mounted key contents. Deployment and target/key provisioning need their own captain decision after a reviewed PR exists. Keep existing coordinator sweeps and native nudges until a separately approved live cutover.

## 2. Event and delivery identities

Capture an immutable `WebhookEvent` under a unique `(event_type, source_kind, source_id, source_version)` and one `WebhookDelivery` under `(event_id, target_id)`. Store exact JSON bytes and their SHA-256 once. Do not reserialize on retries, and do not put timestamps generated at dispatch into the body. Every target retry/replay preserves the logical event UUID, payload hash and receiver idempotency key `agentboard:event:<uuid>`. Per-target delivery UUIDs distinguish sender ledger entries, not separate coordinator work items.

The body is a projection of the shared #276 event envelope agreed with the native-wake work: `schema_version`, `id`, `type`, `occurred_at` and `source{kind,id,version}` identify one canonical occurrence; canonical public references sit in `refs`, links in `links`. Routing and delivery data (target ID, delivery/attempt IDs, key ID, signature, timestamps of sends, receipts) never enter the body; they live only in headers and the sender ledger. Every target, retry and replay correlates to the same `id`. `source.kind` names the canonical source (`decision`, `decision_policy_evaluation`, later `pull_request`, `workflow_run`); `source.id` is its public ID; `source.version` is the canonical revision of that source captured with the transition. `(type, source.kind, source.id, source.version)` is the capture uniqueness key. `decision.applied`, if ever exposed, comes only from the canonical applied transition, never from a transport receipt. The umbrella #276 change owns the shared schema; this transport projects it.

Example body shape (placeholders, not fixture credentials):

```json
{
  "schema_version": 1,
  "id": "<event UUID>",
  "type": "decision.created",
  "occurred_at": "<canonical source time>",
  "source": {
    "kind": "decision",
    "id": "<decision UUID>",
    "version": "<canonical source revision>"
  },
  "refs": {
    "decision_id": "<decision UUID>",
    "task_id": "<public task ID>",
    "agent_id": "<public requester ID>"
  },
  "summary": "Captain approval requested",
  "links": {
    "board": "https://agentboard.example.com/tasks/<encoded task ID>"
  }
}
```

The summary is selected from server constants by event/decision kind. Never truncate and forward raw question text: truncation is not redaction. The consumer fetches the actual question through its separately authorized board API. Optional fields for other event types are public source IDs and canonical HTTPS links only. JSON is bounded to 16 KiB; links derive from configured public board origin and validated canonical GitHub identities, with path segments encoded. Configuration supplies destination URLs, never the event body. Tokens, paths, question/findings/answer/body content and error text are absent from payload and telemetry.

Capture runs after canonical source mutation under the existing task/decision or PR observation lock order, before commit, taking event/outbox locks last. No callback from an outbox claim into a source transaction. Uniqueness adopts the retained identical event; same source key with different immutable bytes is an explicit conflict. Failure to persist a subscribed event rolls back its source transaction; network/config-secret availability is checked later and cannot roll back committed board work. Configuration invalidity is surfaced as readiness failure rather than silently accepting an enabled but lossy capture mode.

## 3. Signature and receiver contract

Headers: `Content-Type: application/json`, `Agentboard-Signature: t=<unix>,v1=<lowercase hex>`, `Agentboard-Key-Id: <public key ID>`, `Agentboard-Event-Id: <event UUID>`, and `Idempotency-Key: agentboard:event:<uuid>`. Key IDs use a bounded ASCII slug, event UUIDs canonical lowercase, timestamps decimal seconds. Reject ambiguous/multiple header values. TLS verification is always enabled.

The signature is HMAC-SHA256 of the UTF-8 bytes:

```text
<timestamp>.<exact raw JSON body>
```

This is exactly Stripe's `timestamp.body` signing input, because the coordinator's Grok Bot routine verifies only that format (coordinator answer on the board, 28 Nov 2026). The event ID is already bound because it is inside the signed body. `Agentboard-Key-Id` and `Agentboard-Event-Id` are informational: a receiver uses the key ID to pick a verifier during rotation and must check that the event header equals the body `id`, but neither header is a signing input. The receiver looks up an allowed, non-revoked key, enforces a 300-second timestamp tolerance, computes the signature over raw bytes, and compares the 32-byte MAC in constant time before parsing/acting. The sender chooses a new timestamp/signature for each attempt. Raw HMAC bytes never enter logs or ledger.

Mounted secret files contain one bounded key with at least 32 bytes of entropy, created by the operator; use a documented newline convention rather than arbitrary whitespace trimming. The approved layout is a Kubernetes Secret volume (projected `..data` symlink chain, as in the inbound workflow-hook mount) under the configured trusted key root. Resolve the configured path fully at read time and accept it only when every symlink hop and the final target stay inside the trusted root's real path and the final target is a regular file that is not group- or world-writable. Reject any resolution that escapes the root, dangling or looping links, non-regular targets, and oversized/empty keys; report only `signing_unavailable`, never the path or link target. Read at attempt time, keep bytes in process memory only for signing, and never persist them. Tests generate ephemeral keys during execution; no secret-valued fixtures or known signing secrets are committed.

Rotation stages the new public key ID/verifier first, retains the previous verifier for the explicitly approved overlap, then switches the sender manifest. Pending old-revision deliveries require explicit replay binding; successes stay delivered. Revocation removes the verifier immediately; no unsigned fallback. Retain key IDs and revisions in attempt history, with no key contents. The deployment decision owns the overlap duration and actual file provisioning.

The receiver atomically persists `(event_id, payload_sha256)` and enqueues one durable coordinator work item before returning 2xx. Recovery of coordinator invocations after that enqueue belongs to the handling owner, not to this transport. An identical duplicate returns 2xx without another work item; same ID/different bytes is rejected/audited. A crash before commit retries; a crash after commit before response deduplicates. A webhook is notification evidence, not permission to answer, merge, deploy or apply linked instructions. HTTP 2xx means accepted, not handled; board inbox/decision acknowledgements remain separate.

## 4. HTTPS destination safeguards

Targets are operator-controlled, exact HTTPS URLs without userinfo, query, fragment or embedded credentials. No redirects, proxy inheritance or insecure TLS fallback. Bound connect/receive and total request time to ten seconds, response bytes to 4 KiB, and concurrent sends to two per board. Drop response bodies after classification; never include them in an exception/log. Reject loopback, private, link-local, multicast, unspecified and metadata-service addresses, including IPv6 and IPv4-mapped forms. Explicit private-network support is outside v1; no “allow all” switch.

Resolve and validate every returned address for each attempt. Pin the chosen validated address for that connection while preserving the configured hostname for SNI and certificate validation, so a second DNS lookup cannot bypass admission. If the available HTTP client cannot prove DNS pinning, target readiness is unsupported and dispatch stays disabled; unit URL validation alone is insufficient. Real transport tests use a disposable remote HTTPS receiver under a test-only injected resolver/transport boundary and never relax production validation.

## 5. Delivery, retries and dead letters

Use the existing Oban infrastructure with one small dedicated queue, plus a minute-scale bounded pending-state repair job. Jobs carry only delivery UUID. The ledger, not the job schedule, owns attempts. A claim increments a generation and reserves a 60-second lease under a row lock; an overlapping worker cannot send. Admission rechecks pause, target revision, age and attempt limits. Budget is charged at send admission: the claim commit durably reserves one attempt row, and every reserved attempt counts against the ten-send budget whatever its outcome, including `outcome_unknown` after a crash or lost lease, even if the crash happened before bytes left the host. This keeps the cap strict at the cost of occasionally spending an attempt that never transmitted. HTTP and signing occur outside the transaction. A non-2xx or failure result commits only against the exact generation/claim token; expired results cannot overwrite a newer attempt. Expired claims become `outcome_unknown` and retry the same logical event after the lease, retaining the ambiguous attempt. A confirmed 2xx always wins: any attempt of the delivery that commits a 2xx records `delivered`, even if it was the tenth attempt, its lease had expired, or exhaustion had already moved the row to `dead_letter`; `delivered` is terminal and later results are recorded on their attempt rows only.

Proposed policy: at most ten admitted sends per replay generation and at most 24 hours from admission/replay. Exhaustion is evaluated after the tenth attempt's outcome is known (or becomes `outcome_unknown`): only a non-2xx, failed or unknown tenth outcome moves the delivery to `dead_letter`. Backoff starts at 60 seconds, doubles to a 3600-second cap, and adds up to 20% positive jitter. HTTP 429 honors a valid Retry-After capped at one hour and bounded by remaining event age; malformed values use normal backoff. Connection failures/timeouts, 408 and 5xx retry. Other non-2xx statuses, including redirects and authentication failures, dead-letter immediately. Any 2xx records transport acceptance. Missing config/secret parks without consuming a physical-send attempt, but the 24-hour deadline still applies. Readiness failure does not produce tight retry loops.

States are `pending`, `sending`, `retry_wait`, `parked`, `delivered` and `dead_letter`. Immutable attempt rows retain started/finished times, sequence, claim generation, key ID, target revision, sanitized outcome code, HTTP status and next eligibility; no headers, body echoes or exception text. Ledger, attempt and readiness reads are captain-only in v1: they sit behind the existing captain boundary in `Agentboard.Auth.ApiAuthPolicy` for both API and admin/LiveView surfaces, because board-wide rows reveal when any task entered a captain gate, which target received it, whether it failed and who authorized replay. Seat, worker and helper tokens receive no board-wide ledger or readiness access; a seat continues to see its own decision through existing decision reads. The captain sees all sanitized ledger fields (IDs, states, timestamps, target ID/revision digest, key ID, outcome code, HTTP status, replay actor/reason); no role can read secrets, secret paths, headers, signatures or bodies through these surfaces. Non-consuming paginated reads filter pending/dead-letter state before limiting, expose oldest due age and per-target counts, and never read/ack source messages. The repair sweep searches due/expired state with bounded keyset pagination, not a max-ID watermark; lower-ID late commits remain discoverable.

Captain-authorized replay names exact dead-letter/parked delivery IDs, records actor/reason/new target revision, resets the bounded replay window, and retains all prior attempts. Replay keeps the event/body/idempotency identity. Delivered rows cannot be reset through ordinary replay. No unrestricted replay-all or automatic redirect adoption. Retain all events, deliveries, attempts, dead letters and replay records; this change adds no expiry, pruning or archive. Ledger growth is therefore unbounded until a separately authorized retention policy defines a horizon. Receivers must likewise keep dedup keys while replay remains possible. Any future pruning requires its own approval.

## 6. Producer matrix and implementation order

| Event | Source identity and admission | Slice |
| --- | --- | --- |
| `decision.created` | New canonical request UUID, including promotion; exact request retries emit nothing new. | First required |
| `decision.answered` | First canonical answer transition per request UUID, including approved policy answers; ack is not an answer event. | First |
| `decision.escalated` | Immutable policy ledger UUID with result `escalated`; no prose inference or synthetic escalation of every open request. | First |
| `pr.merged` | Accepted merged observation for canonical PR; unique first merge occurrence, independent of CI passing. | Second |
| `pr.conflicted` | Accepted canonical conflict episode/head/base identity; stable polls emit nothing new, a new episode can notify. | Second |
| `ci.failed_on_main` | Accepted default-branch failure keyed by repository/run/run-attempt; unfenced webhook cues cannot notify. | Second |
| `coordinator.missed` | Companion liveness policy's durable missed-cadence episode; no heartbeat inference in this transport. | Dependency gated |
| `coordinator.judgment_required` | #186 active typed `needs_judgment`/`captain_addressed` Message ID after its source/channel election. | Third, dependency gated |

The enqueue API accepts an allowlisted type, exact source key, public reference projection and canonical timestamp. It is internal, transaction-only, returns retained event/delivery references, and does not mutate source handling. Transport readiness reports supported producers separately from enabled subscriptions. Unknown/unimplemented subscriptions are refused or visibly unsupported, never reported active. Optional blocker/claim-expiry adapters stay separate from the first slice and must reuse canonical occurrences and channel election before they can be enabled.

## 7. Validation and operations

Remote API/PostgreSQL/receiver tests must prove atomic source rollback; same-source concurrent dedup; stable raw bytes and key across retry/replay; multi-target isolation; pause/disable/revision changes; stale-claim fencing; 429/5xx/permanent errors; uncertain response loss; dead-letter age/attempt limits; mounted-key rotation/revocation; rejected unsafe DNS/redirects; no-body telemetry; receiver crash-before/after-commit dedup; captain-only, non-consuming ledger authorization/pagination; and fresh/upgrade migration behavior. Independent receiver verification must reconstruct the signing contract rather than call the sender's signing helper as its oracle.

Source tests must execute canonical request/retry/answer/policy flows and accepted PR/CI commits; do not assert implementation strings. Full local builds are prohibited. All builds/tests run with `./scripts/bazel` and remote config, subject to the shared three-build limit. Use no-mistakes for publication, fresh-base revalidation, immediate PR task linking and exact-head CI. Keep the leased worktree through review; never merge or deploy. File a separate captain decision for target/key provisioning and deployment after a PR is ready, and keep all polling/native delivery owners until an approved cutover proves receiver acceptance and handling.
