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
Payloads SHALL contain only version/type/time, public IDs, validated URLs and server-generated summaries, bounded to 16 KiB. They SHALL exclude arbitrary questions, findings, answers, message bodies, credentials and secret material. Delivery telemetry SHALL exclude payload echoes, signature values, target credentials, response bodies and unsanitized exceptions.

#### Scenario: Question contains sensitive text
- **WHEN** a request question includes a token or private narrative
- **THEN** the webhook contains only the public request references and fixed kind summary, never any question substring

### Requirement: Authenticated safe HTTPS transport
The sender SHALL use verified HTTPS without redirects, unsafe-address access or DNS re-resolution bypass, and SHALL sign exact bytes with HMAC-SHA256 over timestamp, public key ID, event ID and body. The header SHALL use t/v1 syntax. Keys SHALL be mounted files, never inline config/logs/fixtures. Receivers SHALL enforce freshness, key revocation and constant-time MAC validation before effects.

#### Scenario: Altered or stale delivery
- **WHEN** a receiver sees changed body/key/event headers or a timestamp outside its 300-second tolerance
- **THEN** it rejects the request without creating work

#### Scenario: DNS or redirect targets private address
- **WHEN** a configured host resolves to an unsafe address, rebinds, or redirects
- **THEN** dispatch fails closed without sending signed data to that destination

### Requirement: Bounded at-least-once delivery and replay
The ledger SHALL own generation-fenced claims, attempt history, ten-send/24-hour replay windows, bounded exponential backoff and Retry-After, permanent-error dead letters and exact-ID captain replay. Ambiguous timeout/crash outcomes SHALL retry the same event identity. Replay SHALL preserve immutable event bytes and prior attempts; delivered rows SHALL NOT reset through ordinary replay. Reads SHALL be authorized, paginated and non-consuming.

#### Scenario: Receiver committed but response was lost
- **WHEN** the sender retries after the receiver committed a delivery and its work item
- **THEN** the receiver acknowledges the identical event without creating another logical work item

#### Scenario: Retry budget exhausted
- **WHEN** a delivery reaches ten actual sends or its 24-hour deadline
- **THEN** it becomes visible as a retained dead letter and sends no more without explicit authorized replay

#### Scenario: Worker loses its lease
- **WHEN** an older claimed attempt returns after a newer claim exists
- **THEN** its result cannot overwrite the current delivery state

### Requirement: Rotation preserves event identity
Key rotation SHALL use distinct public key IDs and explicit receiver verification overlap/revocation, with no unsigned downgrade. Old target revisions SHALL require authorized replay binding. Test keys SHALL be generated ephemerally during execution.

#### Scenario: Retry after rotation
- **WHEN** an operator authorizes an undelivered event for the new target/key revision
- **THEN** it has a fresh signature and timestamp but the same event ID, body hash and receiver dedup key
