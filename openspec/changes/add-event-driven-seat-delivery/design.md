# Design

## Context

Builds on `add-server-wake-intents-host-delivery`, existing cooperation
deliveries and #153. Context #476 establishes dedicated Codex 0.172.0 native
submit and both live receipts on macOS. It used an ephemeral thread, so it does
not establish conversation recovery or adoption. Context #474 holds the external
webhook proposal.

The server already has a post-commit signal path: PostgreSQL `NOTIFY` on
`ab_tasks`/`ab_messages` feeds one supervised `LISTEN` connection, Phoenix
PubSub, and the `tasks/watch` and `messages/watch` NDJSON snapshot streams. Each
stream subscribes before its initial read and re-reads on every invalidation.

## Goals / Non-Goals

Goals: give a new seat one entry point to become ready and to reconnect after
interruption; give a running seat a non-disruptive enrollment check with an
honest readiness result; preserve the current conversation, checkout, claim and
in-flight work. A board event conveys source identity and eligibility, with no
new execution authority.

Non-goals: a wake never claims, renews, acknowledges, applies a decision or
marks work handled.

## Decisions

### Client wake on existing streams (task 1.0)

`agentboard wait` follows the caller's own `messages/watch` (`to=self`,
`unread=true`) and `tasks/watch` (`owner=self`) streams and exits after the first
snapshot that holds new work:

- an unread DM that was not already reported;
- a non-terminal task assigned to the caller that has no claim (`task.assigned`);
- a task whose claim is newly expired (`claim.expired`).

Decision answers already commit a DM to the requester in the answer
transaction, so they wake through the message rule. `held_by_decision` stays
true while a decision is answered but unapplied, so it is not a trigger.

A local state file records the reported DM IDs that are still unread and the
last observed actionable assignment or claim per task. Tracking IDs rather than
a high-water mark keeps a decision answer that commits after a higher-ID peer
DM visible. A task wakes only on a transition into an actionable state, so a
seat's own renewals and updates never wake it; each snapshot is compared with
the previous one, and a new assignment or a new claim that expires wakes again. The file is advisory: the
board stays the authority, unread DMs stay unread until `msg read`, and deleting
the file reports all pending work again. The first snapshot of every
(re)connect is a full read of durable state, so work committed between waits or
during a disconnect is reported immediately. The command issues only GET
requests.

Each wait holds two watch reservations (the server allows 5 per agent and 20
per client IP by default); `--no-tasks` drops to one. A Mac running more than
ten seats behind one IP needs `API_WATCH_LIMIT_IP` raised or `--no-tasks`.

Claude Code resumes a session when a `run_in_background` command exits, which
turns `wait` into a true idle wake for interactive Claude seats. Harnesses
without that facility keep explicit check-in until a native transport below is
qualified for them.

### Shared event and wake signal

Use one versioned event envelope agreed with #153: `schema_version`, `id`,
`type`, `occurred_at`, `source {kind,id,version}` and canonical references.
Routing and attempt/receipt identifiers are separate. One canonical occurrence
keeps its ID across recipients and retries. Commit the canonical event and its
scheduling reference together, then signal scoped subscribers. The signal
triggers a bounded durable read. Subscribe before reconciliation and reconcile
again after reconnect so a missed notification cannot strand work.

The server freezes one attempt before native I/O and keeps the existing receipt
and uncertainty semantics. A successful HTTP webhook response or native queue
acceptance cannot apply a decision or mark an item handled. Emit
`decision.applied` from the canonical applied transition. Limit external output
to approved IDs, links and safe summaries.

### Managed launcher and recovery

Resolve the task-bound worktree and verify the exact physical checkout before
starting a harness. Use protected host provisioning and per-worker credentials.
Record the authoritative session ID, process generation, repository scope and
binding epoch after native inspection. Start dispatch only after a successful
bind and health check.

Recover the existing process and binding if identity still matches. When only
the launcher restarts, reattach its control connection and reconcile retained
attempts. When the native process is gone, verify it has stopped and resume the
exact retained conversation before rebinding a new generation. A harness that
cannot resume surfaces a recovery failure; recovery never creates a blank
conversation. The dedicated ephemeral Codex pilot profile does not meet this
persistence requirement.

### In-place adoption

Inventory the running process or endpoint without writing terminal input. Adopt
only when the harness exposes the exact native conversation and an ingress
boundary that handles drafts, busy turns, approval state and duplicates. Gate
eligibility per session. Failed adoption leaves the original process,
conversation, worktree and claim intact.

| Harness | Evidence | Candidate |
| --- | --- | --- |
| Claude Code | `run_in_background` resumes the session on exit; standalone `claude-code-acp` absent | `agentboard wait` now; test a pinned ACP client and Channels later |
| AGY 1.5.19 | ACP initialize, new session and one model turn passed | Managed ACP with resume conformance |
| Gemini CLI 0.56.0 | ACP protocol 1 initialized in an isolated subprocess; `loadSession=true` advertised | Verify resume and prompt before enabling |
| Codex 0.172.0 | macOS dedicated app-server live receipt pilot passed; Zed `codex-acp` absent | app-server for the first managed Codex slice |
| Herdr 0.9.0 | Prompt transport lacks atomic recipient and composer conditions | Terminal host only until a guarded boundary is proved |

## Risks / Trade-offs

- A reconnect may race a committed event or a replaced process. Treat the stream
  as an availability notification and the ledger as the authority.
- Generation fencing rules out adopting retained evidence as a new attempt.
  Preserve the journal and expose uncertain delivery for reconciliation.
- `wait` state is per host, board URL and agent ID. Overlapping waits for one
  agent ID are not coordinated: each can report the same DM. Run one wait per
  agent.
- `wait` runs no client timer, but a claim expiry commits nothing, so its wake
  arrives through the server's existing five-second watch fallback re-read.
- An A->B->A reassignment with no claim in between, made while the waiter is
  disconnected, may not wake until the server wake-ledger slice.

## Migration Plan

Ship `agentboard wait` with the next CLI release and the bundled skills; seats
adopt it by updating the CLI and skills, with no server rollout. Verify managed
launch and recovery on disposable seats first, then run one scoped live canary.
Verify in-place adoption separately for each session type before enabling it.
Disabling the event subscription or one binding stops new dispatch while keeping
pending work and receipts. The signed-webhook rollout stays independently
deployable.
