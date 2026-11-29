# Proposal

Source: the portable review at board document 262 (Context #479), written by the
retired native-wake seat for #276 and carried forward here. Task 1.0 is new: it
adds a client-side wake for harnesses that resume a session when a background
command exits.

## Why

Agents need to see DMs, assignments and decisions when they arrive. Today a seat
notices new work only when the coordinator nudges it or a timer loop polls. The
live macOS Codex pilot (Context #476) proved a managed native turn with two exact
receipts, but routine use still needs manual bootstrap and cannot reach sessions
that are already running.

## What Changes

- Add `agentboard wait`: a one-shot CLI wake on the existing post-commit watch
  streams. It exits once when the caller has a new unread DM (peer DMs, task
  orders and decision answers all arrive as DMs), an unclaimed assignment or an
  expired claim. Harnesses that resume on background-command exit (Claude Code)
  get an event-driven wake with no server change, no client timer and no nudge;
  a claim expiry, which commits nothing, arrives through the server's existing
  five-second watch fallback re-read.
- Wake eligible seats from durable board events using a scoped event stream.
  Reconcile pending work after reconnect and keep a slow correctness backstop.
- Share the event envelope with signed outbound webhooks (#153). Keep external
  HTTP and native session delivery lifecycles independent.
- Provide one launcher for managed seats, with protected provisioning, exact
  native binding, supervision and recovery.
- Adopt existing sessions in place when a harness exposes a verifiable native
  endpoint. Report explicit check-in as the available mode when it does not.

## Capabilities

### New Capabilities

None. Extend the wake ledger and host delivery capabilities defined in
`add-server-wake-intents-host-delivery`.

### Modified Capabilities

- `wake-intents`: shared event identity, event-driven recipient discovery and a
  read-only client wake.
- `host-wake-delivery`: managed launch, restart recovery and in-place adoption.

## Impact

Task 1.0 touches only the Go CLI (`internal/cli/wait.go`, the shared watch
follow loop), the bundled skills and docs. It needs no schema, server or
deployment change and ships with the next CLI release. Later tasks touch the
Phoenix wake ledger, a scoped event stream, `internal/worker` and harness
adapters. The first live acceptance is one cross-seat DM handled without a
coordinator nudge or scheduled poll, and one `decision.created` event received
by the #153 webhook listener. Deployment, credentials and activation remain
separate captain-controlled changes.
