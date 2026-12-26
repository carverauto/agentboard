# Release process

Releases are built, tested, and packaged with Bazel on BuildBuddy remote execution:

```bash
./scripts/bazel test //:acceptance
./scripts/bazel build //:release_artifacts
```

`//:release_artifacts` contains static `agentboard` binaries for Linux and macOS (amd64 and arm64) with `SHA256SUMS`, the OTP release archive, and the Linux amd64 dashboard and CLI OCI images with their digests. Linux amd64 binaries execute natively in the acceptance tests; Linux arm64 runs under pinned QEMU on the amd64 executor.

The dashboard image uses a pinned Ubuntu Noble base, UID/GID 10001, release state under `/tmp`, and Erlang distribution turned off. Deployments supply a read-only root filesystem and a writable, bounded `/tmp`. The CLI image carries the static `agentboard` binary as its entrypoint and runs as `nobody`. The repository's `Dockerfile` builds an equivalent image for people without the Bazel setup ([building](setup/building.md)).

Pinned `.deb` downloads use the primary package pool first and the upstream
archive as a fallback when the pool rotates packages. Both sources must match
the same SHA-256 pin. The URL lists and hashes live in the
[PostgreSQL fixture module](../build/integration/postgres.MODULE.bazel) and
[release runtime module](../build/release/runtime.MODULE.bazel).

## Automation

- **BuildBuddy workflow** (`buildbuddy.yaml`): on pushes and pull requests to `main`, runs `//:acceptance` and builds the release artifacts and `//k8s:manifests`. It needs a `BUILDBUDDY_API_KEY` secret; `scripts/ci-bazelrc` writes it to the gitignored `.bazelrc.remote` without logging it.
- **Docker images workflow** (`.github/workflows/docker.yml`): builds both Dockerfiles and runs the Compose smoke test on pull requests and on pushes to `main` that touch a build path. Merges touching only docs, `openspec/`, `k8s/` pins, or other repo metadata skip it (same allowlist on both triggers).
- **Container images workflow** (`.github/workflows/images.yml`): after a push to `main` or a `v*` tag, runs `//:acceptance` and builds both images on BuildBuddy, then pushes them to `registry.carverauto.dev/agentboard/{dashboard,cli}`:

  | Trigger | Tags |
  | --- | --- |
  | Push to `main` | `sha-<commit>` and `latest` |
  | Push of tag `vX.Y.Z` | `sha-<commit>` and `vX.Y.Z` |

  `sha-<commit>` tags are immutable; deploy by digest. Pushes to `main` that touch only non-image paths (`k8s/`, `docs/` except the CLI-embedded pages, `openspec/`, `contrib/`, other repo metadata, or Markdown outside the CLI bundle) skip the build; the Markdown the CLI embeds (`skills/**`, `docs/coordinator/adapters/grok-bot.md`, `docs/api.md`, `docs/quota.md`, `docs/participation.md`, `docs/context.md`) still builds, and `v*` tag pushes always build. On every pull request targeting `main`, the workflow runs a secret-free plan job: it prints the tags it would push and checks the reference overlay. The PR trigger has no path filter so changes to transitive test inputs cannot silently skip acceptance. Trusted same-repository PRs, excluding Dependabot, also run `//:acceptance` on BuildBuddy at the exact PR head using the dedicated `agentboard-pr-tests` environment configured below. That job exposes the BuildBuddy key and pull-only Harbor build credentials to trusted PR code, persists no checkout credential, and contains no image-publishing or release-creation steps or publisher-secret references. Acceptance can build images and release artifacts as test dependencies. Fork and Dependabot PRs remain plan-only. PR-test approval and ref restrictions must pass before the job runs; rejection stays blocked rather than bypassing protection. Same-repository is a trust requirement, not a sandbox: trusted PR code can access supplied build credentials. Main/tag publication continues to use `agentboard-release` and its secrets below; that environment is unchanged.
- **[Publish workflow](../.github/workflows/release.yml)** (manual) accepts only its pinned release tag, which must already point to a commit on `main`. It reruns the remote acceptance targets and packaging, pushes the verified OCI digest to the maintainers' registry, and creates a **draft** GitHub release with the binaries, checksums, release archive, image reference, and a matching Kustomization. It runs in the protected `agentboard-release` environment with these secrets (values are provisioned out of band and never recorded in Git):

  | Secret | Purpose |
  | --- | --- |
  | `BUILDBUDDY_API_KEY` | Remote execution |
  | `HARBOR_BUILD_USERNAME`, `HARBOR_BUILD_PASSWORD` | Pull-only access to the mirrored base image |
  | `HARBOR_USERNAME`, `HARBOR_PASSWORD` | Publishing the agentboard images |

Push the pinned tag from the approved commit on `main`, then dispatch the
publish workflow with that tag. Review the draft before publishing it as a
prerelease.

## Protected PR-test environment setup

A repository administrator must complete and verify this setup **before the
workflow environment switch is pushed or any run references it**. GitHub can
automatically create a missing environment without protections or secrets.
Do not rely on auto-creation. No additional readiness variable is required.
See [GitHub's environment setup documentation](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments).

1. In repository **Settings → Environments**, create `agentboard-pr-tests`.
   Do not change `agentboard-release` or its release-only restrictions.
2. Enable **Required reviewers** and select the maintainer who will approve
   these jobs. For a single-maintainer setup, leave **Prevent self-review**
   unchecked so that maintainer can approve runs they initiate. If enabling
   self-review prevention, first add an independent reviewer who can approve
   those runs. The restriction concerns the run initiator, not merely its PR
   author; one listed reviewer's approval is sufficient.
3. Disable **Allow administrators to bypass configured protection rules**.
4. Select **Selected branches and tags**. Add a **Branch** rule with the exact
   pattern `refs/pull/*/merge`; no tag rule or unrestricted-branch setting is
   needed. GitHub checks the workflow's `GITHUB_REF`, not the checked-out SHA.
   Thus a PR run uses a merge ref such as `refs/pull/212/merge` even though the
   job explicitly tests the PR head. A release environment allowing only main
   or release tags rejects that ref before any tests run.
5. Under **Environment secrets**, configure only these existing build-purpose
   credentials through GitHub's secure settings UI:
   - `BUILDBUDDY_API_KEY`: authorized remote execution/cache/build-event access.
   - `HARBOR_BUILD_USERNAME` and `HARBOR_BUILD_PASSWORD`: the existing pull-only
     account for mirrored build inputs.
   Do not add `HARBOR_USERNAME`, `HARBOR_PASSWORD`, deployment credentials or
   other publisher credentials. Verify that publisher secrets are confined to
   the release environment, rather than inherited repository/organization
   scopes accessible to PR jobs. A separate environment cannot remove inherited
   access. If isolation is not already configured, stop for an administrator's
   explicit access-setting change; do not silently copy or broaden secrets.
6. Verify the environment exists, saved reviewer/ref/bypass controls match the
   checklist, and only the intended secret names and scopes are configured
   without displaying their values. Only then publish the workflow change and
   approve its exact-head test run. A later rejection or missing configuration
   is a blocker, not permission to weaken these controls.

[GitHub's protection-rule reference](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments)
explains merge-ref matching and reviewer controls;
[deployment review guidance](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/review-deployments)
explains the self-approval restriction.

## Rules

- The application Deployment and the migration Job reference the **same image digest**. Commit the digest through deployment review before rolling out.
- A local build digest is not proof that the registry contains that image. Never deploy a placeholder tag (`build-required`) or reuse a version tag for changed content.
- Run migrations (`bin/agentboard eval 'Agentboard.Release.migrate()'`) from the release that will serve traffic, before it takes traffic. Migrations are additive and forward-only; roll back by deploying an earlier compatible digest against the newer schema.
- The server connects to PostgreSQL over TLS and verifies the certificate and hostname using `DATABASE_CA_FILE`. `DATABASE_URL`, when supplied, overrides the split `DATABASE_*` fields; startup refuses a `DATABASE_URL` that disables verification (`ssl=false`, `sslmode=disable/allow/prefer`) without printing credentials.
- CLI users download the platform binary and `SHA256SUMS` from the GitHub release and verify the checksum before installing ([CLI guide](setup/cli.md)).

The maintainers' own rollout runbook is in the [reference deployment](deploy/reference-farm01.md).

## Schema 6: audited Board and Evidence actions

The schema-6 release adds `agents_versions`, `tasks_versions`,
`messages_versions`, and the append-only `board_action_events` log. It retains
all existing primary keys, task history, evidence, and HTML bytes. Migrations
are repeatable and upgrade schema 4 through the existing schema-5 migration.
Audit history starts with this application's first Ash mutation; historical
`task_events` remain the public timeline and are not backfilled as Ash events.

API and LiveView board reads share Ash queries. Board lifecycle, message, and
evidence writes execute through Ash actions in the request process and the
PostgreSQL pool. Task state, PaperTrail versions, AshEvents, and the compatible
SQL timeline projection commit in one transaction. A failed audit or timeline
insert rolls all of them back. The operation metadata records the registered
agent, model, harness, and operation version; it never rewrites earlier
attribution. Heartbeats do not produce durable versions or events, and audit
records omit document HTML, raw quota payloads, and private agent metadata.
The existing quota latest-observation projection remains a SQL read; replacing
that projection with a domain read is still pending.

Task-row locks precede lease clock sampling; revisions are compared on Ash
updates. Agent validation is a read, without a shared actor-row write lock.
AshEvents locks use signed 64-bit hashes of the resource and record ID, so an
unrelated task can write while another task's audit insertion waits. Evidence
retries lock their own task or caller/digest key. No GenServer serializes these
queries. Audit tables reject update, delete, and truncate; there is no public
replay action.

Deploy the migration and application from the same immutable image. The old
schema-5 application can read the additive schema after an image rollback, but
its SQL writes will not produce the new audit records. Document any such gap;
do not drop the audit tables or downgrade `board_schema`. The schema-6
application refuses traffic until its required tables and version exist.

This stage does not add PR polling, CI verdicts, follow-up tasks, a completion
gate, or the Mattermost bridge. Those remain in
`openspec/changes/adopt-ash-and-monitor-pr-ci/tasks.md`. The operation boundary
is documented in [the Archify diagram](architecture/ash-board-actions.html).

## Schema 7: durable PR submission inventory

This additive stage introduces the `Agentboard.Delivery` domain with canonical
`PullRequest` and immutable `TaskLink` resources. GitHub owner/repository case
aliases resolve to one PR identity. The PR number is stored as text so an
already-valid decimal identifier is not narrowed to a bigint. PR inputs must
be an exact HTTPS GitHub URL of at most 2048 bytes, with no trailing newline
or other suffix. Multiple tasks can link the same PR; each link retains its
first submitting agent, model, harness and source timeline event. A later
actor who links that same URL does not replace the earliest submitter.
Handoff, reassignment, terminal status, clearing a URL or replacing it cannot
erase that submission or rewrite its attribution. Clearing a URL does not
create a new submission.

Explicit task create/edit/link requests that contain a PR write the task,
PaperTrail versions, AshEvents, compatible timeline and inventory in one
transaction. Failures leave none of those writes committed. The task row is
locked before the canonical PR identity; audit locks stay scoped to their
resource/record. There is no actor-wide lock, shared SQL GenServer or provider
request inside this transaction.

`Agentboard.Delivery.discover(after_task_id, limit)` reconciles one keyset page
of current task PR URLs, including Done, Cancelled and archived tasks. Its
limit is 1–100, default 100; callers continue `next_cursor` until nil and start
from the beginning on the next sweep. Every task is re-read under its own row
lock, and uniqueness makes retries and overlapping sweeps idempotent. Failed
pages return an error so callers must retry rather than advance a cursor.
The earliest timeline event that introduced that canonical URL supplies
historical attribution; later ownership/status snapshots do not. Links lacking
that evidence remain explicitly unknown, with no inferred submission time or
borrowed current owner.
Historical task and timeline records are never modified or synthesized into
Ash audit records. URLs replaced before this stage are not reconstructed from
all historical task events; existing current links and subsequent submissions
are the inventory cutoff.

Migrate and run the same immutable schema-7 image. The migration adds three
Delivery tables and raises the readiness requirement to schema 7. Repeat
migration preserves inventory and historical data. Roll back only the image,
retaining the additive tables and schema version: a schema-6 writer remains
compatible but omits new PR submissions from the inventory until reconciliation
runs. Record that gap and fix forward. Do not drop immutable PR/link/version
history or run a down migration.

This stage establishes inventory for later scheduling. Provider
credentials, CI verdicts, the PR dashboard/API/CLI, completion guard and
follow-ups remain pending in the approved OpenSpec change
(opt-in inventory catch-up is the next section; reservation state is
[schema 8](#schema-8-poll-reservation-foundation); observation scheduling is
[schema 9](#schema-9-observation-scheduling-budgets)).
An inventory record alone makes no assertion about CI health. See the
[Archify submission and discovery diagram](architecture/pr-inventory.html).

## Inventory catch-up worker

Set `AGENTBOARD_PR_DISCOVERY_ENABLED=true` on the server to enable one-minute
AshOban reconciliation of current task PR links. It defaults to false. The
stable worker is `Agentboard.Delivery.ReconcileLinks`, on the separate
`delivery_discovery` queue with concurrency **one per pod**; housekeeping
keeps its own queue. Recompute total database demand when increasing replicas.
This worker discovers links. Observation scheduling is
[schema 9](#schema-9-observation-scheduling-budgets). GitHub/BuildBuddy
collection, CI verdicts and follow-up creation remain separate unfinished
stages of the approved change.

Each job scans at most 100 linked tasks in keyset order, including Done,
Cancelled and archived tasks. If another page exists, it persists a cursor-only
continuation before completing. Every task is reconciled in its own short
transaction, using the same task/PR locks and Ash actions as live submissions.
A crash before or after continuation insertion can replay a page safely;
canonical identity and immutable task-link uniqueness provide correctness.
Oban's incomplete-job uniqueness bounds duplicate scheduling, and the next
minute's root sweep recovers missing or exhausted page jobs. New submissions
already record inventory in their task transaction.

Jobs survive worker restarts in PostgreSQL. Failures enter Oban's normal
five-attempt retry/backoff path, and failed/discarded jobs remain inspectable
until the configured Pruner retention. The feature switch also fences the action
itself: an existing queued job snoozes for 60 seconds while disabled, without
writing inventory or falsely completing. Queue pause/resume and explicit retry
use normal Oban operations; an operator-paused queue must be deliberately
resumed. Disabling catch-up does not disable housekeeping or Board/API queries.
Catch-up adds no migration of its own and no provider credential in job
arguments. Retain additive inventory/audit tables during an image rollback.

Historical submitting model/harness values are copied exactly, including
whitespace; normalization is never evidence of a different agent identity.
This fixes the initial inventory resource's inherited Ash string trimming
without rewriting previously retained immutable links.

## Schema 8: poll reservation foundation

Migrate and serve the same immutable schema-8 release. The additive PollState
and enrollment-version tables preserve schema-7 submission inventory, legacy
IDs, task history and HTML bytes. Existing canonical PRs start due and unknown
at the migration timestamp; runtime enrollment audits start with new writes.
Observation defaults off through `AGENTBOARD_PR_OBSERVATION_ENABLED`, separate
from inventory catch-up. This stage supplies internal bounded reservation and
failure-backoff actions only; it installs no provider scheduler, CI verdict,
repair task or session notification. See [current-head observations](github-ci-observation.md) for the enablement state.

Retain the additive schema during an image rollback. Old schema-7 writers do
not enroll polling rows. Reconciliation of missing canonical inventory is
[schema 9](#schema-9-observation-scheduling-budgets). Full cutoff/concurrency
and rollback contracts are in [PR polling foundation](ci-polling.md), with
[the implemented architecture](architecture/pr-polling-foundation.html).

## Schema 9: observation scheduling budgets

Migrate and serve the same immutable schema-9 release. The additive
`delivery_provider_budgets` table is operational admission state. Existing
PollState rows, backoff, inventory, history and audit bytes are preserved;
migration does not reset due times or invent observations. Repeat migration
is harmless. Readiness requires at least schema 9 and that table.

`AGENTBOARD_PR_OBSERVATION_ENABLED` still defaults to false. Enabling it at
boot installs the scheduler; this schema adds no provider collector, CI
verdict, repair task, session notification or public route. See [current-head observations](github-ci-observation.md) for the enablement state.

Roll back by deploying an older compatible image and retaining schema 9,
jobs, evidence and budgets. Do not drop the additive table or run a down
migration. Scheduling, pacing, disabled queued jobs and reconciliation are
in [PR polling foundation](ci-polling.md), with
[the implemented architecture](architecture/pr-observation-scheduling.html).

## Schema 10: current-head CI observations

Migrate and serve the same schema-10 image. Readiness now requires schema 10 and
`delivery_ci_snapshots`. The additive immutable snapshot table, nullable
PollState base/head snapshot/lifecycle pointers and nullable provider-wide
cooldown preserve existing source history, operational budgets and backoff.
Migration creates no historical snapshots or passing projection; repeat is
harmless. Meaningful observation changes use Ash audit hooks.

Observation remains default-off. The collector delivers head-only sampled
failure/pending/unknown evidence; clean checks are not passing until the later
repository-policy gate. No public PR route, completion guard, repair task or
worker wake is added. Credentials/configuration and exact bounds are in
[current-head observations](github-ci-observation.md).

Rollback disables both observation/discovery as appropriate, retains schema 10,
jobs, snapshots, budgets and history, and deploys a compatible prior digest.
Forward/repeat preservation is remotely tested; actually booting a prior binary
and enabling a live observer are separate first-release rollout gates. No down
migration or evidence deletion is permitted.

## Schema 11: server accountability and delivery

Migrate and serve the same schema-11 image. Migration `20261007000500` adds
the Cooperation tables (subscriptions, bindings, credentials, events,
deliveries, batches, attempts, receipts), delivery obligations and the
passing-snapshot constraint; readiness now requires schema 11. Existing
schema-10 snapshots, projections, inventory, history and provider budgets are
preserved; repeat migration is harmless.

Cooperation dispatch and reminder wakes stay default-off through
`AGENTBOARD_COOPERATION_ENABLED`; configured head policy comes from server-side
`AGENTBOARD_CI_POLICIES`. Behavior, bounds and protocol live in
[server accountability](server-accountability.md) and the
[worker API](worker-api.md), not here.

Roll back by disabling cooperation/observation as appropriate, retaining
schema 11, pending/uncertain attempts, exact receipts, obligations and
history, and deploying a compatible prior digest. No down migration, cursor
rewind, task auto-reclaim or uncertainty clearing is permitted.

## Schema 12: Mattermost shared-bot chat and coverage

Migrate and serve the same schema-12 image. Migration `20261007000600` adds
the `conversation_coverage` per-worker per-channel ledger;
`20261007000601` renames the bridge outbox source index to the
Ash-expected name and bumps `board_schema` to 12; `20261007000602` drops
the superseded per-agent identity registry (Phase 1 shared-bot redirect,
GH #37 decision). Readiness now requires schema 12. Existing board,
evidence, delivery and bridge-outbox history is preserved; repeat
migration is harmless.

Every agent message posts through the ONE shared bot with per-agent
attribution (header line plus structured props); agents hold no
Mattermost credentials. Message bodies stay authoritative in Mattermost.
Behavior, bounds and operation live in the
[agent-chat runbook](setup/mattermost-agent-chat-runbook.md), not here.

Roll back by retaining the schema-12 tables and deploying a compatible prior
digest. No down migration or coverage deletion is permitted.

## Schema 15: agent availability and assignment provenance

Migrate and serve the same schema-15 image. Migration `20261008000300`
adds the `availability_policies` table with immutable version history, the
`tasks.assignment_authorized` grant flag, and the `task_order` message kind;
readiness now requires schema 15. Existing tasks keep their history with no
grant, no availability policy is seeded, and repeat migration is harmless.

Behavior, precedence, expiry, and routing eligibility live in
[agent availability](setup/availability.md), not here. The upgrade proof
checks retained history alongside the empty-policy default.

## Schema 22: Mattermost elastic per-agent bots

Migrate and serve the same schema-22 image. Migration `20261008002200`
adds the `mattermost_agent_bots` mapping table (agent id unique,
Mattermost user id unique, AshCloak-encrypted token, lifecycle state);
readiness now requires schema 22. Without a provisioner credential or
cloak key everything stays on the phase 1 shared bot, so existing chat
behavior is unchanged; repeat migration is harmless. (Reserved as 17
during development; renumbered to 22 after main advanced to 21.)

Behavior, provisioning, rotation, and disable procedures live in the
[agent-chat runbook](setup/mattermost-agent-chat-runbook.md), not here.

Roll back by retaining the schema-22 table and deploying a compatible
prior digest. No down migration or bot-mapping deletion is permitted.

## Schema 14: PR mergeability and base watch

Migrate and serve the same schema-14 image. Migration `20261008000200` adds
nullable base-ref/expected-base fields to polling state, durable branch watches
and unique per-head rebase follow-up receipts. Readiness requires schema 14 and
the new tables. Existing snapshot bytes, PR attribution, board history, documents,
context and provider backoff are retained. Old snapshots have unknown mergeability.
The minute `ScheduleBases` AshOban job uses existing delivery queues. Provider
I/O runs outside reservation transactions and shares the 60/minute GitHub budget;
there is no process-wide SQL or provider-call singleton. Branch generations fence
late replies. Changed-SHA revisions own durable 100-PR invalidation pages, with
minute catch-up for a discarded continuation or a crash before enrollment.
Unknown provider computation retries in 60 seconds; denials retain evidence and
honor existing cooldowns. Cooperation remains independently configurable and
must be enabled for new rebase tasks/notices/wake intents. No flag or deployment
change is implied by this release.

Roll back to a schema-compatible image while retaining the additive data and
explicitly deciding observation/cooperation settings. Do not run destructive down
migrations, reset budgets, prune receipts, or erase pending/uncertain worker delivery.
Remote acceptance is owned by `//build/integration:pr_conflicts_test`, with
provider, polling, scheduling, accountability, merged-Review and fresh/upgrade
migration contracts in their existing sibling targets.

### Schema21: terminal CI obligation disposition (#103)

Migration `20261008002100` adds nullable resolution reason and snapshot proof
without replacing failed-head evidence. Already-resolved historical rows receive
`legacy`; this does not assert passing CI. Migrate before serving this image;
the readiness/API fence requires schema21. The marker never lowers a newer schema.

A fenced merged/closed PR observation or an explicit Done/Cancelled transition
of its own repair task closes the machine episode through audited Ash actions.
Pending/received failure, reminder and digest notices are suppressed atomically;
handled deliveries, original failure events, task history and CI qualification
remain intact. No repair task is auto-completed. An explicitly dismissed failing
head does not recreate an episode until a new head, verified recovery after
that disposition, or retained merged/closed lifecycle after that disposition.
A fenced closed observation preserves the retained disposition yet still ends
suppression, so a closed PR reopening can start a new episode.

With PR observation enabled, minute AshOban worker
`Agentboard.Delivery.ReconcileTerminalObligations` recovers terminal repair tasks
and matching retained terminal snapshots in pages of 100 unresolved obligations.
Cursor continuations are persisted jobs; cooperation may remain disabled.
Disabled observation snoozes jobs. Unknown or inconsistent proof stays unresolved.
No provider call, production SQL repair or automatic deployment is required.
Roll back only to a compatible image; retain all disposition/audit history.

## Schema 24: duplicate PR guard

Migrate and serve the same schema-24 image. Migration `20261008002400` adds
the `delivery_duplicate_findings` table with candidate and merged snapshot IDs,
basis (`head_branch` or `task_submission`), and notified recipients, plus the
merged head-identity index; readiness now requires schema 24. Existing board,
evidence, delivery, obligation, and bot history is preserved; repeat migration
is harmless, and no findings are seeded. The stamp uses
`GREATEST(version, 24)`, so it never lowers a higher stamp (ordinal 23 stays
reserved unused; 25 is the shipped agent API credential schema below).

Behavior, ownership, and the publication guard live in
[the duplicate PR checkpoint](verification/duplicate-pr-checkpoint.md), not
here. Duplicate decisions stay owner-only on the duplicate's own live linked
card; a Done original is never reused to host a decision.

Roll back by retaining the schema-24 table and deploying a compatible prior
digest. The down migration refuses a destructive downgrade; no down migration
or finding deletion is permitted.

## Schema 25: agent API credentials

Migrate and serve the same schema-25 image. Migration `20261008002500` adds
the `agent_api_credentials` table (hash-only digests with an immutability
trigger) and the append-only `agent_auth_observations` table; readiness now
requires schema 25. Existing board, evidence, delivery, obligation, and bot
history is preserved; repeat migration is harmless, and no credentials or
observations are seeded. The stamp uses `GREATEST(version, 25)`, so it never
lowers a higher stamp.

Behavior, custody, and the observe/enforce boundary live in
[agent API credentials](setup/agent-api-tokens.md), not here.

Roll back by setting `AGENTBOARD_AUTH_MODE=off` and retaining the schema-25
tables against a compatible prior digest. The down migration raises instead of
deleting credential or audit evidence.

## Schema 28: fair whole-poll budget admission

Migrate and serve the same schema-28 image. Migration `20261008002800` adds
the `delivery_poll_credits` table (bounded whole-poll request credit) and
private polling bookkeeping on `delivery_poll_states` (`budget_deferred_at`,
`unchanged_polls`, `check_fingerprint`, sensitive `github_cache`); readiness
now requires schema 28. Existing board, evidence, delivery, obligation, and
bot history is preserved; repeat migration is harmless, and no observations
are seeded. The stamp uses `GREATEST(version, 28)`, so it never lowers a
higher or concurrent stamp.

Behavior, fairness, conditional-request and cadence contracts live in
[fair PR polling](architecture/pr-poll-budget-fairness.md), not here.

Roll back by disabling PR observation and retaining the schema-28 tables
against a compatible prior digest. The down migration raises instead of
deleting polling bookkeeping.

## Schema 27: default-branch workflow accountability

Migrate and serve the same schema-27 image. Migration `20261008002700` adds
the `delivery_workflow_runs` obligation table (unique repository/run key, run
lease/generation, attempt evidence, immutable-submitter routing, resolution
pointers) and the `delivery_workflow_health` per-workflow green-watermark
table, plus unresolved-run indexes; readiness at that stage required schema 27 and both
tables alongside the shipped auth and poll-credit tables. Current readiness is in
[Schema 31](#schema-31-disabled-recovery-checkpoint). Existing board, evidence, delivery, obligation, and bot history is
preserved; repeat migration is harmless, and no obligations are seeded. The
stamp uses `GREATEST(version, 27)`, so it never lowers a higher stamp (25 is
the shipped credential schema above, 26 remains reserved for parked work; 28
is the shipped poll-fairness schema above, 30 belongs to a concurrent seat,
and 99 is the higher-stamp upgrade proof marker).

Behavior, intake, routing, recovery, and the operator rollout prerequisites
live in [default-branch workflow accountability](default-branch-workflows.md),
not here.

Roll back by retaining the schema-27 tables and deploying a compatible prior
digest. The down migration refuses a destructive downgrade; no down migration
or obligation deletion is permitted.

## Schema 29: universal captain intake

Migration 20261008002900 adds nullable decision identity, retry, TTL and promotion
metadata and extends kind constraints. Existing decisions/history stay unchanged;
the waiting lane is derived. Aggregate stamping uses GREATEST(version,29).
The higher-stamp upgrade fixture is 99, not a migration reservation. Ship a
compatible CLI/skills before enforcing launcher decision-intake diagnostics.
Cleanup defaults off; operators enable it explicitly. Rollback preserves history.

## Schema 31: disabled recovery checkpoint

Migrate and serve the same schema-31 image. Migration `20261008003100` adds
the audited `recovery_episodes` and `recovery_attempts` tables with immutable
version history, incarnation uniqueness and per-attempt identity constraints;
readiness now requires schema 31. Existing board, evidence, delivery,
obligation, and bot history is preserved; repeat migration is harmless, and
capture produces detected dry-run episodes only, never a real restart intent
or attempt. The stamp uses `GREATEST(version, 31)`, so it never lowers a
higher stamp (29 and 30 belong to concurrent seats; 99-range stamps in upgrade
proofs stand in for any higher marker).

Behavior, admission bounds and blocked follow-ups live in the
[stale-seat recovery checkpoint](../openspec/changes/automate-stale-seat-recovery/checkpoint.md),
not here. There is no detector schedule, host restart delivery or escalation
transport in this stage; active capture refuses until the real policy store
and authenticated host boundary ship.

Roll back by retaining the schema-31 tables and deploying a compatible prior
digest. The down migration raises instead of deleting recovery evidence.

## Schema 43: chat spool and private recipient routes

Migration `20261008004300` adds `conversation_spool` and
`mattermost_agent_routes`. It is additive: existing outbox intents, coverage
receipts and messages are untouched, and nothing is created for past sends.
Both tables have no PUBLIC grant. Its `down` refuses to drop them; roll back by
deploying a compatible image, since older code ignores both tables.

Private routes stay off until `AGENTBOARD_MATTERMOST_PRIVATE_ROUTES_ENABLED`
is set with `AGENTBOARD_MATTERMOST_TEAM_ID`. Private notices captured while
off keep `recipient_route_unavailable` and are never replayed later. Generic
`chat send` now answers an unresolved outcome with HTTP 202 and a `state`
field instead of a 503; verified sends and legacy `msg` contracts are
unchanged. See the [agent-chat runbook](setup/mattermost-agent-chat-runbook.md#outbound-spool-and-uncertain-sends).

## Schema 45: work intake

Migration `20261008004500` adds `intake_requests` and `intake_items` and seeds
the reserved `system-intake` identity that attributes card-to-issue links. It
is additive: existing tasks, events and outbox rows are untouched. Both tables
have no PUBLIC grant. Its `down` refuses to drop them, because pending or
uncertain issue intents are evidence against a blind replay; roll back by
deploying a compatible image, since older code ignores both tables.

Intake stays off until `AGENTBOARD_INTAKE_ENABLED=true`, and while off its
routes are unavailable and its outbox does not run. See
[work intake](setup/intake.md).

## Schema 46: fleet activation and backlog refill

Migration `20261008004600` adds `fleet_activations` with immutable version
history, `fleet_refill_assignments` and `fleet_refill_passes`. It inserts the
reserved `fleet-refill` agent and refuses to migrate when that id already
exists. Existing fleets gain no activation row, so they stay inactive.
The stamp uses `GREATEST(version, 46)` and does not define schema 45.
Readiness required schema 46 until schema 47. The down migration raises; roll
back by deploying a compatible image and keeping the new tables. Behavior is in
[Fleet backlog refill](setup/fleet-refill.md).

## Schema 47: seat supply

Migration `20261008004700` adds `requested_seats` and `max_seats` (both 0) to
every `fleet_activations` row, and creates `fleet_hosts` (captain-enrolled
hosts, token SHA-256 and launch cap) and `fleet_launch_intents` with a partial
unique index that allows one outstanding intent per fleet seat. No host is
enrolled and no intent exists after the upgrade, so nothing launches until a
captain enrolls a host with a cap above 0, sets requested and maximum seats,
and `AGENTBOARD_SEAT_SUPPLY_ENABLED` is turned on. The stamp uses
`GREATEST(version, 47)`. Readiness required schema 47 until schema 48. The down migration
raises; roll back by deploying a compatible image and keeping the new tables
and columns, which older code ignores. Behavior is in
[fleet host setup](setup/fleet-host.md).

## Schema 48: helper access and fleet status digest

Migration `20261008004800` expands the `agents.agent_kind` check constraint to
admit `'helper'` and the `agent_api_credentials.agent_credential_scope` check
constraint to admit `'helper'` (with empty `channel_ids`). The stamp uses
`GREATEST(version, 48)`, so it never lowers a higher stamp. Readiness required
schema 48 until schema 49. The down migration always raises, including when no helper
agent or helper credential exists. Roll back by deploying a compatible image
and keeping the widened check constraints, which older code ignores. See
[work intake](setup/intake.md) and the [API reference](api.md#work-intake-schema-45).

## Schema 49: signed outbound webhooks

Migration `20261128230000` adds the outbound webhook event, delivery, attempt
and replay tables. It stamps `GREATEST(version, 49)`. Readiness requires
schema 49 and all four tables. The down migration raises to preserve ledger
history. Roll back by deploying a compatible image and retaining the tables.
See [signed outbound webhook setup](setup/outbound-webhooks.md).
