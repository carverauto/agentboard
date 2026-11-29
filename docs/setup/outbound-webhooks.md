# Signed outbound webhooks

Agentboard can POST a signed notification to an external receiver (for example a
coordinator routine) when a board event happens, so the receiver does not have to
poll. This is the external path; native/ACP delivery into a running agent session
is separate and keeps its own receipts. Design: `openspec/changes/add-outbound-signed-webhooks/`.

The feature is **off by default**. Enabling it, provisioning keys and choosing
receiver URLs are operator decisions.

## Supported events

| Event | Fires when |
| --- | --- |
| `decision.created` | A new captain decision request (including promotion) is created. Exact request retries do not fire again. |
| `decision.answered` | The first canonical answer is recorded, by the captain or an approved policy. Acknowledgement does not fire. |
| `decision.escalated` | A decision-policy evaluation records `escalated`. |

`pr.merged`, `pr.conflicted`, `ci.failed_on_main` and `coordinator.missed` are
reserved v1 names that are **not yet supported**. A manifest that subscribes to
them is refused, and readiness lists them under `unsupported_events`.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `AGENTBOARD_OUTBOUND_WEBHOOKS_ENABLED` | `false` | Capture events for subscribed targets. Off captures nothing and never backfills. |
| `AGENTBOARD_OUTBOUND_WEBHOOKS_PAUSED` | `true` | Stop new send admission. Pending work is retained and sent after resume (within its 24-hour window). |
| `AGENTBOARD_OUTBOUND_WEBHOOK_TARGETS_FILE` | unset | JSON manifest of at most eight targets. |
| `AGENTBOARD_OUTBOUND_WEBHOOK_SECRETS_DIR` | unset | The one trusted root for signing-key files. |
| `AGENTBOARD_OUTBOUND_WEBHOOK_CA_FILE` | CAStore bundle | Replacement CA bundle for receivers with a private CA. |

The queue and minute sweep only start when the board boots with webhooks enabled.

Manifest (no key bytes, ever):

```json
{
  "targets": [
    {
      "id": "coordinator",
      "url": "https://hooks.example.com/agentboard",
      "events": ["decision.created", "decision.answered", "decision.escalated"],
      "key_id": "k2026-11",
      "secret_file": "/etc/agentboard/outbound-webhooks/coordinator"
    }
  ]
}
```

- `url` must be an exact HTTPS URL with no credentials, query or fragment. Redirects
  are never followed. Every DNS answer must be a public address (no loopback,
  private, link-local, CGNAT, multicast or metadata addresses). IPv4-mapped,
  IPv4-compatible and well-known NAT64 addresses are checked against the
  embedded IPv4 address. Other IPv6 addresses must fall within `2000::/3`,
  excluding `2001:db8::/32` and `2002::/16`. The connection is pinned to the
  validated address while TLS verifies the configured hostname.
- Changing a target's URL, events, key ID or key path creates a new **revision**.
  Pending deliveries for the old revision park as `configuration_changed` and only
  move to the new revision through an explicit captain replay.

### Key files

Each key file holds at least 32 random bytes (hex or base64 text is fine). Exactly
one trailing newline is ignored. Mount keys as a Kubernetes Secret volume under the
trusted root; the projected `..data` symlink layout is supported:

```yaml
volumes:
  - name: outbound-webhook-keys
    secret:
      secretName: agentboard-outbound-webhooks
      defaultMode: 0440
containers:
  - volumeMounts:
      - name: outbound-webhook-keys
        mountPath: /etc/agentboard/outbound-webhooks
        readOnly: true
```

Every symlink hop and the final file must stay inside the trusted root; the final
file must be regular and not group- or world-writable. Anything else reports
`signing_unavailable` (no path is logged) and the delivery waits without using
its send budget.

Rotation: deploy the new key under a **new** `key_id` to the receiver first, keep
the old verifier for the agreed overlap, then switch the manifest. Reusing a key
ID for new key material is not supported. Revocation removes the verifier; there
is no unsigned fallback.

## Wire format

```text
POST <target url>
Content-Type: application/json
Agentboard-Signature: t=<unix seconds>,v1=<lowercase hex HMAC-SHA256>
Agentboard-Key-Id: <key_id>
Agentboard-Event-Id: <event UUID>
Idempotency-Key: agentboard:event:<event UUID>
```

The body is the shared event envelope with public references only. Question,
findings, answer and message text never appear; fetch them through the board API.

```json
{
  "schema_version": 1,
  "id": "<event UUID>",
  "type": "decision.created",
  "occurred_at": "<canonical source time>",
  "source": {"kind": "decision", "id": "<decision UUID>", "version": "<source revision>"},
  "refs": {"agent_id": "<requester>", "decision_id": "<decision UUID>", "decision_kind": "merge", "task_id": "<task>"},
  "summary": "Captain merge decision requested",
  "links": {"board": "https://agentboard.example.com/tasks/<task>"}
}
```

The signature is Stripe-compatible: HMAC-SHA256 with the shared key over

```text
<t>.<exact raw body bytes>
```

so a stock Stripe-style verifier works (configure it to read the
`Agentboard-Signature` header). `Agentboard-Key-Id` and `Agentboard-Event-Id` are
informational: use the key ID to pick a verifier during rotation, and check the
event header equals the body `id`. The event ID is bound through the signed body.

Test vector (fake key, not a secret): key `test-vector-key-not-a-secret-0123456789`,
`t=1795900000`, body
`{"schema_version":1,"id":"00000000-0000-8000-8000-000000000001","type":"decision.created"}`
gives `v1=a887fb301ea0acbac4d1a7f494415a7a92f94349bbd4e092403bcadd903a2cc2`.

## Receiver contract

1. Read the raw body bytes before parsing.
2. Look up an allowed, non-revoked key by `Agentboard-Key-Id`.
3. Reject when `|now - t| > 300` seconds.
4. Compute the HMAC over `t.body` (raw bytes) and compare in constant time.
5. Check `Agentboard-Event-Id` equals the body `id`.
6. In one transaction, store `(event_id, sha256(body))` and enqueue one work item,
   then return 2xx. An identical duplicate returns 2xx without new work; the same
   ID with different bytes is rejected and audited.

```python
import hashlib, hmac, time

def verify(raw: bytes, headers: dict, keys: dict) -> bool:
    key = keys.get(headers.get("Agentboard-Key-Id", ""))
    parts = dict(p.split("=", 1) for p in headers.get("Agentboard-Signature", "").split(",") if "=" in p)
    if key is None or set(parts) != {"t", "v1"} or abs(time.time() - int(parts["t"])) > 300:
        return False
    message = f'{parts["t"]}.'.encode() + raw
    expected = hmac.new(key, message, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, parts["v1"])
```

A 2xx means **accepted**, not handled. A webhook is a notification: it never
authorizes answering a decision, merging, deploying or acting on linked text.
Recovering the receiver's own work after it accepted an event is the receiver's job.

## Delivery, retries and dead letters

- Each target gets one delivery per event. Every retry and replay sends the same
  event ID, body bytes and idempotency key with a fresh timestamp and signature.
- At most **ten admitted sends** per replay generation and **24 hours** from
  capture or replay. An admitted send counts even when its outcome is unknown
  (crash or lost lease), so an eleventh send never happens.
- A confirmed 2xx always wins: it marks the delivery delivered even on the tenth
  attempt or after exhaustion was recorded.
- Backoff: 60 s doubling to 3600 s with up to 20% jitter. `429` honours a numeric
  `Retry-After` up to one hour. Timeouts, connection errors, `408` and `5xx` retry.
  Other statuses (including redirects and `401/403`) dead-letter immediately.
- States: `pending`, `sending`, `retry_wait`, `parked`, `delivered`, `dead_letter`.
- History (events, deliveries, attempts, replays) is retained with **no pruning**;
  growth is unbounded until a separate retention policy is approved. Receivers
  must keep dedup keys while replay is possible.

## Captain-only API

Board-wide rows reveal when any task entered a captain gate, so these endpoints
accept only the verified captain capability:

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/api/v1/settings/outbound-webhooks` | Readiness: enabled/paused, per-target revision, key ID and signing status. No URLs or paths. |
| GET | `/api/v1/outbound-webhooks/deliveries?state=&target=&limit=&cursor=` | Paginated, non-consuming ledger rows plus per-target counts and oldest due age. |
| GET | `/api/v1/outbound-webhooks/deliveries/:id/attempts` | Attempt history: sequence, generations, key ID, revision, outcome, HTTP status. |
| POST | `/api/v1/outbound-webhooks/replay` | `{"ids": [...], "reason": "..."}`: exact-ID replay of `dead_letter` or `parked` deliveries onto the current target revision. Delivered rows cannot be replayed. |

## Known limitations (slice 1)

- Captain replay binds a parked delivery to the target's current revision without rechecking that the target still subscribes to the event type. Replay only what you intend that receiver to see.
- If webhooks are enabled but the targets manifest is missing or invalid, events are not captured (readiness reports status `invalid`); fix the manifest before relying on delivery.
- The minute sweep is the only recovery for lost jobs; a delivery can wait up to a minute past its due time.
- Live delivery to a real receiver is verified only by the deploy-time test decision, not by CI.
