# Signed outbound board webhooks

## Why

[Issue #153](https://github.com/carverauto/agentboard/issues/153) needs a captain decision request to wake an external coordinator through a signed POST instead of waiting for its next inbox sweep. Existing `DecisionWake` and `Wake.Intent` records serve host-owned seat delivery; they are not outbound HTTP subscriptions. Mattermost delivery is another independent projection.

This proposal defines the outbound transport separately from `add-server-wake-intents-host-delivery`. It requests implementation review before product-code changes. It does not authorize deployment, key provisioning, endpoint setup, or retirement of any polling routine.

## What Changes

- Add a board-wide, default-off webhook configuration with named, explicitly configured HTTPS targets, event subscriptions, mounted signing-key files, and an independent dispatch pause.
- Capture immutable events and per-target deliveries in the canonical source transaction. Deliver after commit through Oban, with stable event/idempotency identities, fenced claims, bounded retries, retained attempt history, and captain-authorized dead-letter replay.
- Use plain Stripe-compatible HMAC-SHA256: header `t=<unix>,v1=<hex>` over `<t>.<exact body bytes>`, so a stock Stripe-style verifier (the coordinator's Grok Bot routine) can check it. The event ID is bound through the signed body; the key ID travels in an informational header. Rotate mounted keys without renumbering events or replaying completed work.
- Use the shared #276 event envelope (`schema_version`, `id`, `type`, `occurred_at`, `source{kind,id,version}`) with canonical references kept separate from routing, attempts and receipts. Webhooks are the external path; ACP/native delivery remains the in-session path with its own receipts.
- Emit public IDs, board/GitHub URLs, event type, and server-generated summaries only. Exclude free-form question/findings/answer/message bodies, headers, tokens, secrets, and remote response bodies.
- Deliver `decision.created` first, followed by `decision.answered` and policy-backed `decision.escalated` on the same transport. Follow with canonical PR/CI events; expose unavailable producers explicitly. Preserve the #186 typed coordinator-message adapter and its zero-routine-event rule.
- Provide captain-only, non-consuming, board-wide ledger/attempt reads and per-target readiness; retain all ledger history until a separately approved retention policy exists (no pruning in this change); and document receiver verification/deduplication behavior. HTTP acceptance never answers a decision or acknowledges an inbox item.

## Capabilities

### New Capabilities

- `outbound-signed-webhooks`: configuration, atomic capture, safe transport, rotation, ledger, retries and replay.
- `outbound-webhook-producers`: canonical decision, PR, CI and coordinator event adapters with explicit readiness boundaries.

### Modified Capabilities

None in the main specification inventory. Preserve decision holds, #156 seat-wake ownership, #186 inbox classification/channel election, and existing CI evidence fences.

## Impact

Phoenix/Ash resources and source actions, additive PostgreSQL migration, an Oban queue/recovery sweep, captain-only API/admin inspection/replay surfaces, runtime file-reference configuration, receiver example, and remote integration tests. No broker or new host daemon. Reserve an unused schema ordinal with the coordinator before implementation; this proposal allocates none.

The first bounded implementation PR is transport plus the three decision producers. Subsequent slices connect PR/CI and coordinator sources under the same capability. A `coordinator.missed` alarm requires the companion liveness contract; it must remain unsupported until that canonical producer exists. No implementation slice alone claims all of #153 complete.
