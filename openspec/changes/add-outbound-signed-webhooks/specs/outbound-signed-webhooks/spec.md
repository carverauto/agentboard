## ADDED Requirements

### Requirement: Explicit default-off subscriptions
The board SHALL default capture and dispatch off, accept only bounded named safe HTTPS targets with mounted key references, expose per-producer readiness, and preserve history when disabled or paused. Enabling SHALL NOT backfill prior source transitions. Target revision changes SHALL park pending old-revision deliveries until authorized replay.

#### Scenario: Unconfigured installation
- **WHEN** a captain decision is requested without webhook configuration
- **THEN** canonical decision behavior remains available and no outbound request or historical replay is scheduled

#### Scenario: Destination changes
- **WHEN** an operator changes a target URL or signing key ID while deliveries are pending
- **THEN** old pending deliveries park visibly and do not silently send to the new revision

### Requirement: Atomic immutable capture
The system SHALL capture one immutable event per canonical event-type/source-key and one delivery per event/target in the source transaction, preserving exact body bytes and a stable logical idempotency key across retries and replay. Capture failures for admitted subscriptions SHALL roll back the source mutation. Network work SHALL occur after commit outside source locks.

#### Scenario: Canonical operation retries
- **WHEN** two callers retry the same canonical decision request
- **THEN** one request, one logical decision.created event and at most one delivery per subscribed target are retained

#### Scenario: Rolled-back source
- **WHEN** a subscribed source transaction fails before commit
- **THEN** neither a delivery nor an external POST survives that transaction

### Requirement: Public reference payloads
Payloads SHALL use the shared #276 envelope (`schema_version`, `id`, `type`, `occurred_at`, `source{kind,id,version}`) with canonical public references in `refs` and links in `links`, kept separate from routing, attempt and receipt data, and SHALL contain only those fields and server-generated summaries, bounded to 16 KiB. They SHALL exclude arbitrary questions, findings, answers, message bodies, credentials and secret material. Delivery telemetry SHALL exclude payload echoes, signature values, target credentials, response bodies and unsanitized exceptions.

#### Scenario: Question contains sensitive text
- **WHEN** a request question includes a token or private narrative
- **THEN** the webhook contains only the public request references and fixed kind summary, never any question substring

### Requirement: Authenticated safe HTTPS transport
The sender SHALL use verified HTTPS without redirects, unsafe-address access or DNS re-resolution bypass, and SHALL sign exact bytes with HMAC-SHA256 over `<timestamp>.<raw body>` (Stripe-compatible). The header SHALL use t/v1 syntax. Key ID and event ID headers SHALL be informational; the event ID is bound through the signed body. Keys SHALL be mounted files under one configured trusted key root, never inline config/logs/fixtures. The reader SHALL accept the Kubernetes Secret volume layout, including its projected symlink chain, only when every hop and the final regular-file target resolve inside the trusted root, and SHALL reject escapes, dangling or looping links, non-regular targets and group/world-writable files. Receivers SHALL enforce freshness, key revocation and constant-time MAC validation before effects.

#### Scenario: Projected Kubernetes key mount
- **WHEN** the configured key path is a Kubernetes Secret volume entry whose symlinks resolve without loops to a regular file inside the trusted root that is not group- or world-writable
- **THEN** the key is usable for signing

#### Scenario: Symlink escapes the trusted root
- **WHEN** any hop of the configured key path resolves outside the trusted root
- **THEN** signing is unavailable, the delivery parks without consuming a send, and no path or target is logged

#### Scenario: Altered or stale delivery
- **WHEN** a receiver sees a changed body, an event header that differs from the body ID, an unknown or revoked key, or a timestamp outside its 300-second tolerance
- **THEN** it rejects the request without creating work

#### Scenario: DNS or redirect targets private address
- **WHEN** a configured host resolves to an unsafe address, rebinds, or redirects
- **THEN** dispatch fails closed without sending signed data to that destination

### Requirement: Bounded at-least-once delivery and replay
The ledger SHALL own generation-fenced claims, attempt history, ten-admitted-send/24-hour replay windows, bounded exponential backoff and Retry-After, permanent-error dead letters and exact-ID captain replay. A receiver SHALL durably persist the event and its work item before returning 2xx; a receiver that crashes before that commit returns no 2xx, so the sender retries. Every durably admitted send, including one whose outcome is unknown after a timeout or crash, SHALL consume one attempt of the budget. A confirmed 2xx from any attempt SHALL record the delivery as delivered even when it was the final attempt or exhaustion already occurred. Ambiguous timeout/crash outcomes SHALL retry the same event identity while budget remains. Replay SHALL preserve immutable event bytes and prior attempts; delivered rows SHALL NOT reset through ordinary replay. Ledger, attempt and readiness reads SHALL be captain-only in v1, paginated and non-consuming; seat, worker and helper tokens SHALL have no board-wide ledger access. All ledger history SHALL be retained with no pruning until a separately approved retention policy exists.

#### Scenario: Receiver committed but response was lost
- **WHEN** the sender retries after the receiver committed a delivery and its work item
- **THEN** the receiver acknowledges the identical event without creating another logical work item

#### Scenario: Receiver crashes before commit
- **WHEN** a receiver crashes before durably persisting the event and its work item
- **THEN** it returns no 2xx and the sender retries the same event within its remaining budget

#### Scenario: Retry budget exhausted
- **WHEN** a delivery's tenth admitted send ends non-2xx, failed or unknown, or its 24-hour deadline passes
- **THEN** it becomes visible as a retained dead letter and sends no more without explicit authorized replay

#### Scenario: Final attempt succeeds
- **WHEN** the tenth admitted send receives a 2xx, including one confirmed after its lease expired
- **THEN** the delivery is recorded as delivered, not dead-lettered

#### Scenario: Crash after admission
- **WHEN** a worker crashes after its attempt was durably admitted, whether or not bytes were sent
- **THEN** that attempt is retained as outcome unknown and counts toward the ten-send budget, so no eleventh send occurs

#### Scenario: Non-captain reads the ledger
- **WHEN** a seat, worker or helper token requests board-wide ledger or readiness data
- **THEN** the request is refused and no delivery rows are returned

#### Scenario: Worker loses its lease
- **WHEN** an older claimed attempt returns after a newer claim exists
- **THEN** its result cannot overwrite the current delivery state, except that a confirmed 2xx records the delivery as delivered, even over `dead_letter`

### Requirement: Rotation preserves event identity
Key rotation SHALL use distinct public key IDs and explicit receiver verification overlap/revocation, with no unsigned downgrade. Old target revisions SHALL require authorized replay binding. Test keys SHALL be generated ephemerally during execution.

#### Scenario: Retry after rotation
- **WHEN** an operator authorizes an undelivered event for the new target/key revision
- **THEN** it has a fresh signature and timestamp but the same event ID, body hash and receiver dedup key
