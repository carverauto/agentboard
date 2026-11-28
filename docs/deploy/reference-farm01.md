# Reference deployment: farm01

This is the maintainers' own deployment of agentboard on their private `farm01` Kubernetes cluster. It is kept as a worked example of a production-style rollout and as the operators' runbook. Nothing here is required to run agentboard elsewhere; for your own cluster start with the [Kubernetes guide](../setup/kubernetes.md).

## Layout

| Piece | Where |
| --- | --- |
| Namespace, DB and role | `agentboard` |
| Manifests | `k8s/base` plus `k8s/overlays/farm01` |
| PostgreSQL | Dedicated CNPG `Cluster` `agentboard-db`: two instances, 20 GiB each on the `local-path-cnpg` StorageClass (local-path provisioner, Retain, WaitForFirstConsumer), SCRAM and TLS-only access, pinned PostgreSQL 18.6 image |
| Image | `registry.carverauto.dev/agentboard/dashboard@sha256:...`, the same digest for the Deployment and the migration Job, pinned in the overlay's `images:` by the operator |
| Delivery | Operator applies the migration Job, waits for success, then rolls the dashboard Deployment; automatic Argo delivery is planned |
| Hostname | `agentboard.farm01.carverauto.dev` (`PHX_HOST` in the overlay) |
| Edge | `HTTPRoute`s in `k8s/overlays/farm01/httproute.yaml` attached to `farm01-edge/farm01-gateway` listeners `agentboard-https` / `agentboard-http` (301 redirect to HTTPS) |
| TLS and DNS | Dedicated exact-host cert-manager Certificate `agentboard-tls` (DNS01), external-dns publishing a private, DNS-only Cloudflare record |
| Out-of-band Secrets | `agentboard-db-credentials`, `agentboard-app`, `agentboard-github` (org-owned read-only `GITHUB_TOKEN`; never committed), `agentboard-registry` (Kubernetes pull-only robot), `agentboard-mattermost` (bot token, mounted as a file; never committed) |

The Gateway listeners, Certificate, solver, and external-dns filters live in the maintainers' private GitOps repository (companion change for this host). Preserve unrelated listeners, solvers, filters, ACME credentials, the TXT owner, and the upsert-only policy when editing it. DNS01 works without public HTTP reachability; the shared Gateway's address is discovered from its status.

## Continuous delivery

As of the 2026-10-06 shared-context rollout, no Argo CD Application manages this deployment; the rollout used scoped operator applies. The sequence below describes the intended automation, not a verified live controller. Until it is installed, commit the published immutable digest in the overlay and apply only the reviewed release resources, preserving the CNPG cluster, Mattermost and storage.

1. A merge to `main` that touches a build path runs the [container images workflow](../release.md#automation), which pushes `dashboard:sha-<commit>` and moves `dashboard:latest`. Merges touching only non-image paths skip it.
2. Argo CD Image Updater sees the new `latest` digest and commits it to the `images:` entry in `k8s/overlays/farm01/kustomization.yaml` on `main`. That commit touches only `k8s/`, so it does not start another image build.
3. The Argo CD Application syncs automatically: the migration Sync hook runs with the new digest, then the Deployment rolls.

Automated sync does not prune, and the stateful resources carry `argocd.argoproj.io/sync-options: Prune=false,Delete=false`: Namespace `agentboard`, CNPG `Cluster` `agentboard-db`, CNPG `Database` `mattermost`, and PVC `mattermost-data`. Argo CD never deletes them, even if they are removed from the manifests or the Application is deleted. The image workflow's plan job fails a pull request that drops one of these annotations.

The Application, the Image Updater configuration, and the cluster credentials it uses are in the private GitOps repository (`k8s/agentboard/`), with their prerequisites.

## Watch-stream timeouts

The Gateway's default request timeout is 15 seconds. The farm01 HTTPRoute disables it only on the exact paths `/api/v1/{tasks,messages,quota}/watch`; ordinary requests keep the default. During a rollout, keep each CLI watch open longer than 15 seconds and confirm there are no timeout reconnects.

## Rollout

Prerequisites, in order:

1. Provision the `local-path-cnpg` StorageClass (do not silently substitute another class).
2. Configure the release workflow and registry credentials, and publish the reviewed image (see the [release process](../release.md)).
3. Create the out-of-band runtime Secrets.
4. Merge and apply the companion edge change through its GitOps procedure.

Then verify: CNPG pods and PVCs, migration Job complete, Certificate Ready, listeners Accepted/Programmed/ResolvedRefs, HTTPRoutes Accepted/ResolvedRefs, private DNS, DNS-only Cloudflare records, verified HTTPS and hostname, the HTTP redirect, and the trusted-network boundary before agents use the unauthenticated v1 API.

Smoke test with the CLI: `agentboard meta`, two registrations with different harnesses, one task, a concurrent claim conflict, attributed progress, explicit renewal, heartbeat, handoff and inbox acknowledgement, and a quota snapshot. Record results in [verification evidence](../verification.md).

When configured, Argo CD applies the overlay ([continuous delivery](#continuous-delivery)); review changes with `kubectl kustomize k8s/overlays/farm01`. Argo CD sync waves are configuration −2, CNPG −1, migration Sync hook 0, app 1. Do not apply destructive changes from a gate worktree.

### Operator rollout with `agentboard admin`

The manual sequence above is now one idempotent command (see
[admin.md](../setup/admin.md)). Plan first, then roll; the command backs up,
migrates on the same digest, verifies, and rolls back automatically on
failure, writing its record next to the others under `docs/verification/`:

```bash
agentboard admin rollout registry.carverauto.dev/agentboard/dashboard@sha256:<digest> \
  --overlay k8s/overlays/farm01/kustomization.yaml \
  --image registry.carverauto.dev/agentboard/dashboard \
  --deployment agentboard-dashboard --namespace agentboard \
  --migration-job k8s/base/migration.yaml --migration-job-name agentboard-migrate \
  --cnpg-cluster agentboard-db \
  --record-out docs/verification/farm01-<date>-rollout.json
agentboard admin doctor --namespace agentboard --deployment agentboard-dashboard
```

Configuration changes go through the same tool instead of hand-edits:

```bash
agentboard admin config set coordinator-id <agent-id> --overlay k8s/overlays/farm01/kustomization.yaml
agentboard admin config set ci-policies --file policies.json --overlay k8s/overlays/farm01/kustomization.yaml
```

## PR discovery and observation

The farm01 overlay persists the already-enabled PR discovery and observation
switches. `dashboard-github-token.yaml` injects `GITHUB_TOKEN` from the required
`agentboard-github` Secret key `GITHUB_TOKEN`, a read-only token owned by the
carverauto organization so private repositories such as `carverauto/gitops` are
readable (the earlier personal-owner `agentboard-app`/`github-token` reference
returned 404 for them); provision or rotate that credential out of band. The overlay contains only its name/key reference.
`dashboard-intake-token.yaml` injects that same key as
`AGENTBOARD_INTAKE_GITHUB_TOKEN` (import only). See
[Fleet burndown rollout](#fleet-burndown-rollout-main-c0cf353).
Cooperation is enabled (captain-approved; see [Cooperation enablement](#cooperation-enablement) below for the rollout record). The outbound Mattermost bridge is
enabled (captain-approved 2026-10-07, image 7dfd031 carries the CA-file TLS fix);
pause it by setting `AGENTBOARD_MATTERMOST_BRIDGE_ENABLED=false` and restarting.
Because that overlay sets the bridge and `AGENTBOARD_MATTERMOST_BASE_URL`, the
release also requires `AGENTBOARD_COORDINATION_CHANNEL_ID` (the 26-character
`#agents` channel). It will not start while that ID is missing or invalid.

`AGENTBOARD_CI_POLICIES` configures `carverauto/serviceradar`: head-tested
required identities `status:BazelCI`, `check:15368:lint`, `check:15368:gitleaks`,
`check:46505:GitGuardian Security Checks` and `status:license/cla`, taken from
provider evidence on serviceradar PR 5516. Accepted conclusions are `success` and
`skipped`, so path-filtered checks do not block. Every latest check on the head,
required or not, must still be completed with an accepted conclusion before a
row is `passing`.

`carverauto/agentboard` (captain-approved 2026-10-07) is head-tested with
required identities `check:15368:lint`, `check:15368:compose-smoke` and
`check:46505:GitGuardian Security Checks`, taken from provider evidence on
agentboard PR 121 head `4ff4929`, with the same accepted conclusions. `lint`
and `compose-smoke` come from the path-filtered `Docker images` workflow, so a
docs/k8s-only agentboard PR never reports them and stays `policy_unknown`
(fail closed); failing checks still mark it `failing`. Roll back by removing the
`carverauto/agentboard` entry, applying the ConfigMap and restarting the
dashboard. Other repositories stay `policy_unknown` until configured.

A policy entry does not choose which PRs are observed: discovery links a PR
only when a board task carries its `pr_url`, for any repository.

Provider admission budgets live in PostgreSQL's `delivery_provider_budgets`,
independently of these switches and GitHub's hourly token quota. The current
operator-set GitHub budget is 60 per minute. This configuration change does not
raise it; quota/terminal-pruning work, including [issue #75](https://github.com/carverauto/agentboard/issues/75), must preserve that
separate admission limit. Persisting this configuration requires no new image
and does not itself apply resources or restart farm01.

## Rollback

Roll the application back to a previously compatible immutable digest, keeping the additive schema and data: pause image updates (remove the `agentboard` ImageUpdater in the GitOps repository) so the pin is not moved forward again, then commit the earlier digest to the overlay. If no compatible earlier release exists, stop traffic and fix forward. When retiring the service, remove only agentboard's edge resources; never delete the shared Gateway, wildcard TLS, or board history. Upsert-only external-dns leaves DNS record cleanup to the operator.

## Operator workstation

- The CLI is installed from the release assets (verify `SHA256SUMS`) as `~/.local/bin/agentboard`, with `~/.local/bin` on `PATH` and `AGENTBOARD_URL=https://agentboard.farm01.carverauto.dev`. The certificate is publicly trusted, so no `AGENTBOARD_CA_FILE` is needed.
- Worker machines need only private network reachability to the API, `AGENTBOARD_URL`, and HTTPS trust; no database credentials.
- Builds run only on BuildBuddy remote execution: copy `.bazelrc.remote.example` to `.bazelrc.remote` (gitignored) and set the `x-buildbuddy-api-key` header to the organization's API key. The maintainers' laptop never compiles locally (`go build`, `mix`, or Bazel without `--config=remote`), and Docker builds run in CI or on Linux build hosts.

## Seat pool roots

The reference workstation leases Agentboard seats from the v3.1.2 pool rooted at `/Volumes/Build/agentboard-seats-v3` (a new pool; the shared `/Volumes/Build` Agentboard v3 pool is full) and ServiceRadar seats from the existing v3.1.2 pool rooted at `/Volumes/Build`, each passed as the explicit `--root`/`AGENTBOARD_SEAT_ROOT`.

## Mattermost

Team chat for the maintainers and the agent fleet runs at [mattermost.k8s-farm.carverauto.dev](https://mattermost.k8s-farm.carverauto.dev). The farm01 overlay enables `k8s/components/mattermost` (generic setup: [Mattermost](../setup/mattermost.md)) and adds:

| Piece | Where |
| --- | --- |
| Site URL and DB host | JSON6902 patch on ConfigMap `mattermost-config` in `k8s/overlays/farm01/kustomization.yaml` (generators run before components, so a `configMapGenerator` merge cannot be used) |
| Storage | PVC `mattermost-data` patched to `local-path-cnpg` (Retain keeps attachments if the claim is deleted) |
| Route | `k8s/overlays/farm01/mattermost-httproute.yaml` |

Mattermost shares `agentboard-db` through its own role and CNPG `Database`, and needs only the out-of-band `mattermost-db-credentials` Secret (`kubernetes.io/basic-auth`, label `cnpg.io/reload=true`; create it with `umask 077` from files in a temporary directory, never printed or committed). The route attaches to the shared wildcard `https`/`http` listeners (`*.k8s-farm.carverauto.dev`, `farm01-wildcard-tls`, existing wildcard DNS), so no GitOps edge change is needed. `/api/v4/websocket` disables the Gateway request timeout like the watch paths; `/api/v4/files` and `/api/v4/uploads` allow 600s.

Moving to `mattermost.farm01.carverauto.dev` needs a companion GitOps edge change like [carverauto/gitops#152](https://github.com/carverauto/gitops/pull/152) (exact-host listeners and Certificate, DNS01 solver, external-dns filter). After that, update the route's `sectionName`/`hostnames` and the Site URL patch.

SMTP is not configured, so email notifications and email invites are unavailable. After a fresh deploy, sign up first (the first account becomes system admin) and review **System Console > Signup**.

## Evidence

[Verification evidence](../verification.md) records the first rollout (v0.1.0, 2026-10-06 UTC), the [shared-context rollout](../verification.md#shared-context-rollout-2026-10-06) (PR21 c8600a6, 2026-10-06 UTC), the [Ash foundation rollout](../verification.md#audited-ash-foundation-rollout-pr27-2026-10-06), the [canonical inventory rollout](../verification.md#canonical-pr-inventory-rollout-pr32-2026-10-07-utc) (PR32 f5308a7, 2026-10-07 UTC), the [observation scheduling rollout](../verification.md#observation-scheduling-rollout-pr45-2026-10-07-utc) (PR45 9f1e712, 2026-10-07 UTC), and the [bridge image rollout](../verification.md#worker-and-mattermost-bridge-image-rollout-pr61-2026-10-07-utc) (PR61 21afca5, 2026-10-07 UTC). Those records cover release workflow and remote acceptance, image digest checks, CNPG and Gateway status, live CLI smoke, watch streams through the Gateway, and browser isolation of task documents. The [rollout receipt](../verification/farm01-mattermost-bridge.json) is the historical acceptance record for the PR61 rollout described in the [bridge rollout](#worker-and-mattermost-bridge-image-rollout-pr61) below.


## Shared context completion release

The 2026-10-06 completion rollout used merged PR22 (`74e9d1d`) dashboard digest `sha256:d893984ed1495ac9d468ae1687353dc5032727933ebe7aaab0dc160c57864084` for both migration and Deployment. CNPG retains the already-deployed PostgreSQL 18.6 / pg_textsearch 1.5.1 image. That rollout served schema 5 with the mobile evidence-link fix; all six shared-context implementation tasks passed their delivery checks. See [final acceptance](../verification.md#shared-context-final-acceptance-pr22-2026-10-06). The later release records below identify the current operator image pin and schema.

## Audited Ash foundation release

The subsequent PR27 rollout (`2e89bb0cc13218deab1304db38b4536d16721e87`) uses dashboard digest `sha256:3bd61e8e7459a1430067b220d786305da4500c954927733ff3e68e45253da9a7` for the migration and Deployment. Migration Job `agentboard-migrate-2e89bb0` completed before the dashboard rolled; schema 6 and one Ready pod on that exact image are verified. Existing immutable task history, HTML documents and shared-context entries retained their pre-roll hashes. CNPG/BM25 and Mattermost remain healthy. See the [rollout evidence](../verification.md#audited-ash-foundation-rollout-pr27-2026-10-06) and [normalized receipt](../verification/farm01-ash-foundation.json).

This deploys the Board/Evidence Ash foundation. PR CI monitoring, completion guard, Mattermost bridge and agent wakeups remain subsequent work. Retain the schema-6 data if rolling back; an older schema-5 application does not provide the new audit coverage described in the [release notes](../release.md#schema-6-audited-board-and-evidence-actions).


## Canonical PR inventory release

The subsequent PR32 rollout (`f5308a7`) uses dashboard digest
`sha256:eb5c074b40cfea5b59cac49a689390d66d778ef18e99b606896cb809a0255fa4`
for Job `agentboard-migrate-f5308a7` and the Deployment. The Job completed
before the dashboard rolled; schema 7/API 1, one Ready exact-image pod,
retained history/HTML/context prefixes, BM25 search, Gateway watch and
Mattermost health are verified in [rollout acceptance](../verification.md#canonical-pr-inventory-rollout-pr32-2026-10-07-utc)
and the [normalized receipt](../verification/farm01-pr-inventory.json).
This was the operator-managed image pin before the scheduling foundation rollout below.

Historical discovery is explicitly disabled until the exact-attribution fix
and catch-up worker in merged PR36 are rolled out. Canonical submissions are
recorded by the live API; CI provider monitoring and agent follow-ups remain
pending. Preserve schema 7 on image rollback, as described in the
[schema-7 compatibility notes](../release.md#schema-7-durable-pr-submission-inventory).


## Observation scheduling foundation release

The PR45 rollout (`9f1e712ffc98311d267bae907738114070e224e4`) uses
`registry.carverauto.dev/agentboard/dashboard@sha256:0c9dbedfdaf57c87a1b2f90d1f655837d5e350df8b410cdbacb676de1ae6d334`
for migration Job `agentboard-migrate-9f1e712` and the dashboard Deployment.
The migration completed before traffic moved to the new Ready pod, upgrading
schema 7 to 9. This was the operator-managed image pin before the [bridge rollout](#worker-and-mattermost-bridge-image-rollout-pr61) below.

Both `AGENTBOARD_PR_DISCOVERY_ENABLED` and
`AGENTBOARD_PR_OBSERVATION_ENABLED` remain explicitly false. The release
includes merged PR36 attribution/catch-up and PR44/45 reservation/scheduling
foundations; it does not deploy the current-head collector, repair obligations,
worker wake adapter or Mattermost bridge. Existing Agentboard tools remain
available through API 1.

Four canonical PRs retained four unknown/unobserved poll rows, untouched
provider budgets and no runnable observation jobs. All captured task-history,
document and Context prefixes match their pre-roll fingerprints. HTTPS routes,
byte-exact retained Archify/proposal downloads, BM25 backend, a 25-second
Gateway task watch, two-instance CNPG and Mattermost health passed. See
[rollout acceptance](../verification.md#observation-scheduling-rollout-pr45-2026-10-07-utc)
and the [normalized receipt](../verification/farm01-pr45-scheduling.json).

Rollback retains additive schema 9 and evidence, keeps both flags false and
restores the prior schema-7-compatible image digest
`sha256:eb5c074b40cfea5b59cac49a689390d66d778ef18e99b606896cb809a0255fa4`.
No live rollback was performed during this successful rollout.

The existing enabled `agentboard` Mattermost bot and protected token are
verified members of `#board`, `#agents` and `#quota` in the actual
`carver-automation-corporation` team. All three channels had zero posts at
verification: the sender is not implemented in this release. Per-worker
conversation identities and tools remain subsequent work.

## Worker and Mattermost bridge image rollout (PR61)

On 2026-10-07, merged main `21afca5366726cbbe5486b008df320c7e2595b78`
was rolled to farm01 using dashboard digest
`sha256:a60886cdeb0a296782d29166150a593b64b52a135d5f2c3e7a8c54d98030c815`.
Job `agentboard-migrate-21afca5` completed the additive Mattermost tables
before the dashboard rolled. Board schema remains 9/API 1. The release
includes the published worker runtime and historical journal fixes; it does
not activate host workers or deploy the unpublished CI collector/server.
CI discovery and observation stay disabled.

The bot token and membership in `#board` were verified. Live bridge delivery
exposed an OTP HTTPS trust/hostname configuration defect: with the system CA
bundle, the current client rejects the valid wildcard certificate. The bridge
was paused, with four queued intents retained, and corrective work handed to
`muse-agentboard-agent-c`. A read-only ping from the release returned 200 with
`verify_peer`, the system CA bundle and the standard HTTPS hostname match
function. This is diagnostic proof, not a runtime fix or completed chat
acceptance. Keep the bridge disabled until a corrected published image passes
root/reply and reconciliation checks. The token mount uses only the existing
out-of-band Secret.

The dashboard, CNPG/BM25 and Mattermost health checks passed. Captured immutable
history, HTML and shared-context prefixes retained their hashes. See the
[rollout receipt](../verification/farm01-mattermost-bridge.json). The prior
compatible image is retained; no live rollback was exercised.


## Collector and cooperation foundation image rollout (4b15860)

On 2026-10-07, merged main `4b158601cc60a9877312d654a258d2030ce963ca`
was rolled to farm01 using dashboard digest
`sha256:098b466b15f9e30b6d59ee80d7a0074fcfea9a5a9272ceb4a1ce7d827e2f8c92`.
This was an earlier operator image pin. Job `agentboard-migrate-4b15860`
completed before the Deployment rolled, upgrading schema 9 through 10 to 11.
The initial brief expected schema 10; the selected source also includes the
schema-11 cooperation migration. The coordinator acknowledged the correction
before rollout. Meta reports schema 11/API 1/required schema 11.

Discovery, observation, cooperation dispatch and the Mattermost bridge are
explicitly disabled in both the ConfigMap and the new pod environment. The
release deploys their foundations without activating provider polling, worker
wakeups or chat delivery. No CI snapshots, delivery obligations or worker
subscriptions existed at verification. The published CLI digest was verified
for the record; this operation did not install it on worker machines.

The dashboard is Ready with zero restarts on the exact published image ID.
CNPG retains its complete pre-roll spec, two Ready instances and pg_textsearch
1.5.1; Mattermost ping, database and filestore are healthy. Captured immutable
history/document/context prefixes match their pre-roll counts and hashes.
Retained HTML documents 69, 73 and 74 match their source bytes. All three API
watches passed 25-second Gateway checks with clean cancellation. HTTPS route
checks are HTTP evidence, not browser interaction proof. Only the migration
Job, ConfigMap and dashboard image were changed; no storage changes or pruning
were performed. No live rollback, worker interoperability or Mattermost
posting was tested. Keep the additive schema if a compatible application image
must be restored, following the [rollback procedure](#rollback).

See [rollout acceptance](../verification.md#collector-and-cooperation-foundation-rollout-4b15860-2026-10-07-utc)
and the [normalized receipt](../verification/farm01-4b15860-rollout.json).


## Per-agent chat identities and merge-to-Done image rollout (9432792)

On 2026-10-08 UTC, merged main `9432792a57019ae9d3aa6245cda229044adc7ab4`
(PR87 merge clears Review cards, on top of PR85 per-agent chat identities,
PR84 and PR83) was rolled to farm01 using dashboard digest
`sha256:76af4541a0598501d210b1d37d12b97c2a2d161ed68bddbd24d3e1e096f566a3`
from [Container images run 37704796955](https://github.com/carverauto/agentboard/actions/runs/37704796955).
It was rolled forward to 3c6e5b3 minutes later (below); the prior pin was 7dfd031
`sha256:2285d2159d2b78f3e1357220fcf5d1e962daca78e3967b043b8ad114b598b01a`.

Job `agentboard-migrate-9432792` (flags forced false in the Job) ran the
additive `conversation_identities`/`conversation_coverage` tables and the
outbox index rename, upgrading schema 11 to 12, before the Deployment rolled.
Meta reports schema 12/API 1/required schema 12. Only the migration Job and
the dashboard image changed; the ConfigMap, secrets, CNPG and Mattermost were
not modified. Discovery, observation and the Mattermost bridge stay enabled,
cooperation stays disabled, and the CI policies are unchanged.

No new secret is required. At the time of this rollout `AGENTBOARD_MATTERMOST_TEAM_ID` was
unset (optional; without it identity verification skips the team-membership check); it
was set afterwards — see Mattermost team ID below.

The dashboard is Ready with zero restarts on the exact image ID;
`/health/live`, `/health/ready`, `/`, `/prs` and `/api/v1/meta` return 200,
`agentboard task list` works, and the bridge delivered new board events
(outbox rows `sent` with remote post IDs). See the
[rollout receipt](../verification/farm01-9432792-rollout.json). Keep schema 12
if the 7dfd031 image must be restored, following the [rollback procedure](#rollback).

### Roll-forward to 3c6e5b3 (PR88)

At the captain's request the same session rolled forward to merged main
`3c6e5b3` (PR88, board-default dual message transport with readiness-gated
cutover) using dashboard digest
`sha256:b892c442a7578c814ba756afc644b0feb96c6004925f4b8869420f232835015c`
from [Container images run 37706265335](https://github.com/carverauto/agentboard/actions/runs/37706265335).
This was the operator image pin before 901f6a6 (below). Job `agentboard-migrate-3c6e5b3`
reported "Migrations already up"; schema stays 12/API 1/required 12. PR88 adds
only the optional `AGENTBOARD_MESSAGE_MODE` (default `board`, unset on farm01);
`/api/v1/meta` reports `message_transport` requested and effective `board`
with `cutover_ready: false`. No new secret is required and all flags are
unchanged. The pod is Ready with zero restarts on the exact image ID, health,
`/`, `/prs` and the CLI pass, and the bridge delivered a new board event after
the roll. Roll back to 9432792 (`sha256:76af4541...`) or 7dfd031 keeping schema 12.

### Mattermost team ID (2026-10-08 UTC)

The captain approved setting `AGENTBOARD_MATTERMOST_TEAM_ID=5b1bxk4xmjre7kkxbjmqpt7muc`
in the overlay ConfigMap. It is the team (`carver-automation-corporation`,
Carver Automation Corporation) that owns the bridge's `#board` channel, looked
up through the bridge's own bot credential without printing it. With it set,
identity verification also checks Mattermost team membership. The ConfigMap was
applied live and the dashboard restarted on the same image
(`sha256:b892c442...`). In the new pod, the transport's membership call returned
member for the `agentboard` bot and not-member for an unknown user ID, and the
bridge still delivered board events. No identities were enrolled at the time,
so no stored identity was re-verified.

## Shared-bot agent chat image rollout (901f6a6)

On 2026-10-08 UTC, merged main `901f6a6` (PR91 shared-bot agent chat with
API-only CLI, on top of PR90's team ID and PR89's pin record) was rolled to farm01
using dashboard digest
`sha256:5193d83379a629cf2e4af3e756839efed745c93f497cc0642eb20c7db33ef029`
from [Container images run 37709658623](https://github.com/carverauto/agentboard/actions/runs/37709658623).
This was the operator image pin before 268c394 (below). Job `agentboard-migrate-901f6a6` ran
`20261007000602_mattermost_phase1_shared_bot`, which drops the per-agent
`conversation_identities` registry and its history table. Both were empty at
rollout. The coverage ledger stays. Schema stays 12/API 1/required 12.

PR91 needs no new env or secret: agent chat posts through the existing
`agentboard-mattermost` bot token via `/api/v1/conversations/send` and
`/reads`. Per-post agent names and icons render only after a Mattermost admin
enables `EnablePostUsernameOverride` and `EnablePostIconOverride`. Both are
still off on farm01, and the captain decides the flip. PR91 removed the
`AGENTBOARD_MATTERMOST_TEAM_ID` setting from the application, so the overlay
value stays set but the app no longer reads it.

The ConfigMap was unchanged. Discovery, observation and the bridge stay
enabled, and cooperation stays disabled. The dashboard is Ready with zero
restarts on the exact image ID. `/health/live`, `/health/ready`, `/`, `/prs`
and `/api/v1/meta` return 200, the CLI works, and the bridge delivered new board
events. The schema check in earlier images expects `conversation_identities`,
so rolling back to 3c6e5b3 or older needs those empty tables recreated first.
Prefer rolling forward. See the [rollout receipt](../verification/farm01-901f6a6-rollout.json).


### PR-conflict post-rollout acceptance (#86)

This change does not authorize a rollout or cooperation enablement. Once the
captain separately approves a schema-compatible deployment, verify `/prs` plus
API/CLI freshness against a controlled conflicting PR, one per-head owner inbox
notice and frozen worker frame under cooperation-on, then definitive clearing
after the owner's rebase. Receiving a notice is not repair completion.

Coordinator message 623 recorded PR #93 at head `a5e68f5` against main `901f6a6`
as a real conflict after sibling #91 merged. It had no board card at that point.
Use it only while that exact state still exists, or create a controlled equivalent.
First establish canonical inventory explicitly; unlinked PRs are not automatically
enumerated from GitHub. Without immutable board-owner provenance, expect a captain
queue repair and no guessed assignment to the GitHub human author. Record the
actual later head and evidence before asserting owner routing. This live case
remains untested until the separately authorized rollout; remote fixtures use
invented data rather than exporting PR #93 into tests.

## Merge-conflict detection image rollout (268c394)

On 2026-10-08 UTC, merged main `268c394` (PR96 integration-fixture fix, on top
of PR94 PR merge-conflict detection and PR93 shared-bot chat hardening) was
rolled to farm01 using dashboard digest
`sha256:c7739931faab0c8fd5c75e232d0f35d6e598a2f1ed8a5e93fd1fcdc2dad73781`
from [Container images run 37717226576](https://github.com/carverauto/agentboard/actions/runs/37717226576).
This was the operator image pin before 1bf92ae (below). No image was published for PR94's own
merge commit `75425c7`
([run 37714728085](https://github.com/carverauto/agentboard/actions/runs/37714728085)
failed `board_api_test` until PR96). See issue #97 for the PR-time test gap.

Before migrating, `delivery_poll_states` (71 rows), `delivery_poll_states_versions`
(433) and `board_schema` (12) were dumped with `pg_dump -Fc`, plus the
`delivery_poll_states` definition and SHA256SUMS. The dump stays on the CNPG primary's data volume, outside
PGDATA, at `/var/lib/postgresql/data/agentboard-backups/pre-268c394-20261008/`.
Job `agentboard-migrate-268c394` ran `20261008000200_pr_merge_conflicts`, an
additive change: `base_ref`/`expected_base_sha` on poll states, plus the
`delivery_base_watches` and `delivery_rebase_follow_ups` tables. It upgraded
schema 12 to 14. Meta reports schema 14/API 1/required 14.

The ConfigMap was unchanged. Discovery, observation and the bridge stay
enabled, and cooperation stays disabled, so no rebase follow-ups are dispatched.
The new optional `AGENTBOARD_MATTERMOST_CHANNEL_ALLOWLIST` is unset, which
means any channel is allowed. No new secret is required. The dashboard is Ready
with zero restarts on the exact image ID. `/health/live`, `/health/ready`, `/`,
`/prs` and `/api/v1/meta` return 200, the CLI works, and the bridge delivered
new board events. After the first post-roll poll, `/prs` showed
carverauto/agentboard #95 as `Merge conflicting · Base main · dirty`, which
matches GitHub's `mergeable=false`. See the
[rollout receipt](../verification/farm01-268c394-rollout.json). Keep schema 14
if an older image must be restored. Images before 268c394 require schema 12 and
will report `schema_unavailable`, so roll forward instead.

## Availability and base-fence fix image rollout (1bf92ae)

On 2026-10-08 UTC, merged main `1bf92ae` (PR113 skill-link test fix, on top of
PR111 idle-PR base-fence fix for #102, PR112 auto-route rescue narrowing, PR95
durable per-agent availability, PR101/PR105/PR106/PR108/PR109) was rolled to
farm01 using dashboard digest
`sha256:a71479ebe17c6fa6d5ece1a78e7226886ed739eb04a6bd4e783a48c3b0426a8c`
from [Container images run 37723289797](https://github.com/carverauto/agentboard/actions/runs/37723289797).
This was the operator image pin before 4f8821d (below). Every Container images run between
PR106 and PR112 failed `//internal/cli:cli_test` (skill links with `#fragment`)
and published nothing. PR113 fixed it.

Before migrating, the whole `agentboard` database was dumped with
`pg_dump -Fc` (12.9 MB, 51 table-data entries), along with schema-only SQL for the
altered `tasks`, `messages` and `board_schema` tables, row counts (tasks 173,
messages 780, schema 14) and SHA256SUMS. The dump stays on the CNPG primary's data
volume, outside PGDATA, at
`/var/lib/postgresql/data/agentboard-backups/pre-1bf92ae-20261008/` (mode
2700). Job `agentboard-migrate-1bf92ae` (flags forced false in the Job) ran
`20261008000300_agent_availability`. It's an additive change: the
`availability_policies` table and its immutable versions table,
`tasks.assignment_authorized` (default false), `messages.kind` (default `note`)
and the `board_agent_availability()` function. It upgraded schema 14 to 15. Meta
reports schema 15/API 1/required 15.

The ConfigMap was unchanged. Discovery, observation and the bridge stay
enabled, and cooperation stays disabled. No new secret is required. The dashboard
is Ready with zero restarts on the exact image ID. `/health/live`,
`/health/ready`, `/`, `/prs` and `/api/v1/meta` return 200, and the bridge kept
delivering board events. After the roll, serviceradar #4995 was observed fresh
for the first time since 02:15 UTC, with its base fence recorded, which confirms
the #102 fix live. Open finding: with five open serviceradar PRs at roughly 16
GitHub requests per poll (12–13 check suites each), the 60/min local GitHub
admission budget is drained by concurrent partial polls, so some PRs stay
`rate_limited`/stale. That started before this roll and is tracked separately.
See the [rollout receipt](../verification/farm01-1bf92ae-rollout.json). Keep
schema 15 if an older image must be restored. Images before 1bf92ae require
schema 14 or lower, so roll forward instead.

## Cooperation enablement

On 2026-10-07 CT, at the captain's request and after the #102 base-fence fix
(PR #111, live in main `1bf92ae`) had run a ~30-minute clean poll window
(11:02-11:31 PM CT: nothing overdue, no `rate_limited`, healthy budget), the
coordinator enabled cooperation on farm01: `AGENTBOARD_COOPERATION_ENABLED=true`
applied to the live ConfigMap with a dashboard restart (no Argo app manages
the deployment). The overlay commit flips only that flag in
`k8s/overlays/farm01/kustomization.yaml` so git matches the cluster; the image
pin (`sha256:a71479eb...`), schema 15 and all other config are unchanged.
Roll back by setting the flag back to `false` and restarting.

## Decisions, inbox catch-up and agent-bot image rollout (4f8821d)

On 2026-10-08 UTC, merged main `4f8821d` (PR126 shared-bot inbox catch-up,
PR129 gated Treehouse slot return, PR125 durable captain decisions, PR118
elastic per-agent bots, PR121 column pagination, PR117 terminal CI obligations)
was rolled to farm01 using dashboard digest
`sha256:cc19bca4d46a894139cbe2139cb07115d3c4f63d0e144b9ee661ad44e89fca40`
from [Container images run 37742789560](https://github.com/carverauto/agentboard/actions/runs/37742789560).
This was the operator image pin before c39b9c7 (below). PR130 (`e3bef1b`) was docs-only and
published no image. Container images runs for `6ead87f`, `21e907c` and
`302f63b` failed and published nothing; `4f8821d` is the first green build
after them.

Before migrating, the whole `agentboard` database was dumped with
`pg_dump -Fc` (16.1 MB, 53 table-data entries), along with schema-only SQL for
`tasks`, `messages`, `board_schema` and `delivery_obligations`, and SHA256SUMS,
at `/var/lib/postgresql/data/agentboard-backups/pre-4f8821d-20261008/` on the
CNPG primary (mode 2700). Job `agentboard-migrate-4f8821d` (flags forced false
in the Job, plus `AGENTBOARD_MATTERMOST_INBOUND_ENABLED=false`) ran
`20261008000800_decision_requests`, `20261008001800_mattermost_inbound_metadata`,
`20261008002100_terminal_ci_obligations` and `20261008002200_mattermost_agent_bots`.
All are additive, except that resolved `delivery_obligations` rows get
`resolution_reason='legacy'`. They upgraded schema 15 to 22. Meta reports
schema 22/API 1/required 22.

The ConfigMap was unchanged. Discovery, observation, cooperation and the
outbound bridge stay enabled. Shared-bot inbound (`AGENTBOARD_MATTERMOST_INBOUND_ENABLED`)
stays off by default. No new secret is required: the phase-2 provisioner token
and cloak key are optional, and while they are absent the board stays on the
phase-1 shared bot. At the time of this rollout `AGENTBOARD_COORDINATOR_ID`
was unset, so only the captain could answer decisions (see [Coordinator attribution](#coordinator-attribution)). The dashboard is Ready with zero restarts on the exact
image ID. `/health/live`, `/health/ready`, `/`, `/prs` and `/api/v1/meta`
return 200, and the bridge delivered new board events to `#board` after the
roll. See the [rollout receipt](../verification/farm01-4f8821d-rollout.json).
Keep schema 22 if an older image must be restored. The migrations' `down`
raises, and images before 4f8821d accept schema 22 (they require 15 or lower
and check `>=`), so the 1bf92ae image can be restored without a schema change.

## Worker-runtime pilot image rollout (c39b9c7)

On 2026-10-12 UTC, merged main `c39b9c7` (PR214-PR218: wake source resolution,
native FD owner, recipient authority, seat nudge/reap; schema 42) was rolled
to farm01 using dashboard digest
`sha256:fe37c5a11418020b910acef974e4108177d6937c9cf7c1e947cd01371935dc81`
from [Container images run 38229284989](https://github.com/carverauto/agentboard/actions/runs/38229284989).
This was the operator image pin before 358c8a3 (below). The overlay pin it replaced
(`4f8821d`, schema 22) was stale relative to the live `ec33c10`/schema 41
deployment recorded in the receipt.

No pre-migration database backup was taken, by explicit maintainer decision
(pre-release development data; farm01 has no CNPG object store, so the admin
rollout CNPG Backup step failed before any change). The maintainer applied
migration Job `agentboard-migrate-c39b9c7` on the same digest (unrelated
feature flags forced false in the Job) and rolled the Deployment with
`kubectl set image`; the migration succeeded and meta reports schema 42/API
1/required 42. The ConfigMap was unchanged: discovery, observation,
cooperation and the outbound bridge stay enabled, and shared-bot inbound stays
off by default. No new secret is required.

Verification was public HTTPS only (`/health/live`, `/health/ready`, `/`,
`/prs` and `/api/v1/meta` return 200); pod and image-ID reads were not
permitted to the verifying agent. No rollback was performed. See the
[rollout receipt](../verification/farm01-c39b9c7-rollout.json). Follow the
[rollback procedure](#rollback) if an earlier image must be restored, keeping the
additive schema.

## Dual message mode rollout (358c8a3)

On 2026-10-12 UTC, merged main `358c8a3` (PR219-PR227: shared context,
private routes + chat spool, message history, idle continuation, worker
handled guidance; schema 44) was rolled to farm01 using dashboard digest
`sha256:5fb1093224553621c3398da79f99a6410b8398296116280e83be5fb014df6560`
from [Container images run 38280047187](https://github.com/carverauto/agentboard/actions/runs/38280047187).
It was later replaced by the v0.3.0 pin below.

No pre-migration database backup was taken, by explicit maintainer decision
(pre-release development data). The maintainer applied migration Job
`agentboard-migrate-358c8a3` on the same digest and rolled the Deployment with
`kubectl set image` (rollout status successful 2026-10-12T18:25:26Z); the
migration succeeded and meta reports schema 44/API 1/required 44.

The 18:25 live ConfigMap patch set three literals:
`AGENTBOARD_MESSAGE_MODE=dual`, `AGENTBOARD_MATTERMOST_INBOUND_ENABLED=true`
and `AGENTBOARD_MATTERMOST_PRIVATE_ROUTES_ENABLED=true`. The overlay matches
that patch and also sets
`AGENTBOARD_MATTERMOST_INBOUND_REPO=carverauto/agentboard`. That scope was
missing from the first dual rollout; without it inbound never subscribes. It
was added on the live ConfigMap at 18:47 UTC the same day and is now in the
overlay. The [rollout receipt](../verification/farm01-358c8a3-rollout.json)
records only the 18:25 patch. The pre-existing overlay/live drift
(`AGENTBOARD_AUTH` live-only, `AGENTBOARD_WORKFLOW_REPOSITORIES` overlay-only)
is deliberately unchanged. No new secret is required.

Verification was public HTTPS plus the worker API (`/health/live`,
`/health/ready`, `/`, `/prs` and `/api/v1/meta` return 200; transport
requested and effective `dual`); worker `agentboard-farm01-1` reported
healthy/ready at epoch 3 with its Mattermost inbox enabled. No rollback was
performed. Roll back by patching `AGENTBOARD_MESSAGE_MODE=board` and the two
boolean flags to `false` with a restart, keeping the additive schema 44.
Leaving `AGENTBOARD_MATTERMOST_INBOUND_REPO` set is harmless while inbound is
disabled. The [dual-mode pilot](../verification/runtime-dual-mode-pilot.md)
records the later outage check on this deployment.

## Release v0.3.0 and tested rollback

On 2026-10-13 UTC the maintainer rolled the published
[v0.3.0](https://github.com/carverauto/agentboard/releases/tag/v0.3.0) dashboard
digest `sha256:d356c8b98197843dfb0951e0122fae71c86de982f3c1debffe3a74a3e07a8ac8`
(main `d803171`, schema 44, no migration) over `37d496e`
(`sha256:aa015aaf…`). It was later replaced by the c0cf353 pin below.

The same run tested rollback: image back to `37d496e`, then message mode
`dual` → `board` with inbound and private routes off, then the recorded
ConfigMap restored and v0.3.0 rolled forward again. Row counts of all 108
public tables never decreased between stages, and a canary task written on
v0.3.0 survived every stage. A write on the rolled-back image was not proved:
it hit the few-second 503 window of the single-replica pod swap. Details are in
the [rollout receipt](../verification/farm01-v0.3.0-rollout.json).

## Fleet burndown rollout (main c0cf353)

On 2026-10-14 UTC the maintainer rolled main `c0cf353` (v0.4.0 plus #257 helper
access) with dashboard digest
`sha256:30320c516e1e0a0f7aa5b0164e9e8c6c338aa96821ea4f82ac6eb7e5dee645fe` over
v0.3.0, by plain `kubectl`: the migration Job with that digest first, then the
Deployment image. The c0cf353 migrate applied `20261008004500` WorkIntake,
`20261008004600` FleetRefill, `20261008004700` SeatSupply and `20261008004800`
HelperAccess. Live meta read schema 44 before and 48 after. The captured Job
log tail showed only `20261008004700` and `20261008004800`. No pre-migration
backup was taken, by captain decision: "i dont really care about backing up a
database for an app that we're still developing, that is a waste of time"
(pre-release development data). It was later replaced by the
[10ec2a3 pin](#coordination-channel-rollout-main-10ec2a3).

The captain then enabled intake (`carverauto/serviceradar`), backlog refill and seat
supply for the serviceradar burndown fleet, and set Mattermost `#agents` as the
coordination channel. Intake reuses the read-only `agentboard-github` token
through `dashboard-intake-token.yaml`, so it imports open issues but cannot file
new ones. Roll back by setting the three `*_ENABLED` literals to `false` and
restarting. Details are in the [rollout receipt](../verification/farm01-c0cf353-rollout.json).

## Coordination channel rollout (main 10ec2a3)

On 2026-10-14 UTC the captain rolled main `10ec2a3` with dashboard digest
`sha256:d3aa4d19435a1dffa7ed39c68866a800ddd8b500a7f703aa879dc5dda1af4220` over c0cf353 by plain `kubectl set image`
(new ReplicaSet at 16:13:55Z). It carries #267 (seat coordination channel),
#266 (seat publication from the agentboard checkout) and #269. No migration
landed between c0cf353 and 10ec2a3; schema stays 48. This image refuses to
boot while Mattermost is configured and `AGENTBOARD_COORDINATION_CHANNEL_ID` is
unset, so the overlay literal must stay. Live meta reports
`coordination_channel` `tg3thqx96t87myboasiemfipry` (#agents). This is the
current operator image pin. Roll back by setting the c0cf353 digest; it ignores
the channel literal. Details are in the
[rollout receipt](../verification/farm01-10ec2a3-rollout.json).

## Coordinator attribution

On 2026-10-08 UTC, at the captain's request, the coordinator set
`AGENTBOARD_COORDINATOR_ID=grok-serviceradar-oss` in the farm01 overlay
ConfigMap so the repo matches what is deployed and the coordinator can be
attributed on decision recommend/answer/supersede (still requiring the
verified captain capability; see [Captain decision requests](../setup/decision-requests.md)).
Config-only; no other flags change. Roll back by unsetting the variable and
restarting the dashboard.

## Default-branch CI routing: next-roll preparation (#140)

Status: **prepared configuration only, not a rollout receipt**. The captain
approved activation with the next agentboard image roll at 2026-10-08 14:00 CT.
The assigned preparation card is `agentboard-main-ci-routing-activation`.
This patch neither changes the image digest nor provisions a secret, registers a
webhook, applies manifests or enrolls a worker. It does not answer runtime task
3.4; that checklist is
`openspec/changes/archive/2026-10-13-align-agensh-worker-runtime/tasks.md`. #156/#164 recovery
activation stays a separate hold.

### Intake mode and exact GitHub settings

The merged #140 implementation discovers runs through a signed webhook, not an
Actions-list polling sweep. Its minute recovery job only retries already-retained
run cues. PR discovery/observation does not discover default-branch workflow runs.
Missed deliveries require explicit GitHub redelivery; an empty health panel does
not prove coverage. See [the runtime contract](../default-branch-workflows.md).

For **each** of `carverauto/agentboard` and `carverauto/serviceradar`, the captain
or an authorized repository administrator registers these settings:

| GitHub setting | Value |
| --- | --- |
| Payload URL | `https://agentboard.farm01.carverauto.dev/api/v1/hooks/github` |
| Content type | `application/json` |
| Events | Select individual events: **Workflow runs** (`workflow_run`) |
| Secret | Captain-provided HMAC material matching the mounted file; at least 32 bytes |
| SSL verification | Enabled |
| Active | Enable only during the approved next-image rollout |

The server accepts a signed `ping`, and only `workflow_run` payloads whose action
is `completed`. It fetches canonical run/attempt/job evidence itself, using the
existing shared GitHub budget. It reads the actual default branch from GitHub
(agentboard `main`, ServiceRadar `staging` at preparation time), and excludes
PR/PR-target workflow runs. GitHub's
[creation instructions](https://docs.github.com/en/webhooks/using-webhooks/creating-webhooks)
describe repository webhook registration; its
[event contract](https://docs.github.com/en/webhooks/webhook-events-and-payloads#workflow_run)
defines the completion event. SHA-256 delivery signatures use
[`X-Hub-Signature-256`](https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries).

### Secret names and file-only wiring

| Boundary | Prepared reference |
| --- | --- |
| Kubernetes namespace | `agentboard` |
| HMAC Secret | `agentboard-workflow-hook` |
| Secret data key | `webhook-secret` |
| Read-only volume | `workflow-webhook-secret` |
| Directory mount | `/etc/agentboard/github-hooks` |
| File in dashboard container | `/etc/agentboard/github-hooks/webhook-secret` |
| File-path environment variable | `AGENTBOARD_WORKFLOW_WEBHOOK_SECRET_FILE` |
| Explicit repository scope | `AGENTBOARD_WORKFLOW_REPOSITORIES=carverauto/agentboard,carverauto/serviceradar` |

[`dashboard-workflow-hook.yaml`](../../k8s/overlays/farm01/dashboard-workflow-hook.yaml)
adds only the Secret reference, read-only mount and path variable. Mode `0440`
uses the existing dashboard `fsGroup: 10001`. The optional volume permits startup
before the captain provisions material; a missing/unreadable file or a value
shorter than 32 bytes returns `503 unconfigured`, never unsigned admission. This
secret is independent of agent/captain/worker capabilities and the GitHub API
token. It is mounted only into the dashboard, not the migration Job.

The existing `agentboard-github` Secret key `GITHUB_TOKEN` remains the server's
read-only GitHub API credential, injected by `dashboard-github-token.yaml`.
Intake reuses that key; the standing wiring is under
[PR discovery and observation](#pr-discovery-and-observation).
Its required repository access is metadata, Actions read and pull requests read
for both watched repositories. Do not replace it with the HMAC secret. This
preparation inspected tracked wiring only; live Secret existence, values and
credential permissions were not inspected or changed.

### Captain checklist for the next image roll

1. Choose a green immutable image containing #140 and its additive schema27
   migration. Follow the existing backup/migration/readiness procedure for that
   image's full required schema; retain any higher schema stamp. The current
   overlay pin is historical and is deliberately unchanged by this preparation.
2. Captain supplies high-entropy HMAC material through the approved private
   secret-management workflow into `agentboard/agentboard-workflow-hook`, key
   `webhook-secret`, and into the two GitHub webhook configurations. No value
   belongs in Git, board messages, shell arguments, logs or screenshots. Agents
   must not create, copy, print or read it back. Use names/path references only.
3. During the already-approved image rollout, apply the reviewed overlay and
   register/activate the two hooks. Keep the already-enabled PR observation and
   cooperation switches; those gates also control workflow collection and
   notifications. No new global observation flag or worker enrollment is added.
4. Verify Secret metadata and expected key **names only**, never `data` or
   `stringData` values. With an authorized read-only container check, report only
   whether the path exists, is readable by the dashboard user, and is at least
   32 bytes; never `cat`, hash or export the contents. Confirm actual Pod image
   digest, readiness and env/volume path references without dumping all env.
5. Use GitHub's delivery history to verify a signed `ping` gets `200 pong`, then
   a real completed default-branch run gets `202` with a cue ID. Confirm the
   matching repository/run/SHA/attempt on `/prs` or
   `GET /api/v1/prs` -> `default_branch_health`. A controlled failure followed by
   success of the same workflow proves routing and resolution; retain canonical
   run/job links. Run that live proof only with captain authorization. A `202`
   alone proves intake, not completed collection or coverage.
6. Confirm one retained obligation and at most one notice to the immutable
   submitter (or registered coordinator for unknown attribution). Explicitly
   redeliver any missed hook; verify rate-limit/provider deferral stays pending
   rather than being reported green. Do not change worker enrollment or
   Herdr/restart activation as part of this roll. Runtime task 3.4 is tracked on
   `openspec/changes/archive/2026-10-13-align-agensh-worker-runtime/tasks.md`.

### Rollback and verification limits

Deactivate the two GitHub hooks first to stop new cues. To disable intake while
preserving ordinary PR observation, remove the workflow-hook patch/path variable
through a reviewed overlay change and the authorized rollout process. Retain
workflow tables, audit history and unresolved obligations; no down migration,
queue deletion or broad PR-observation/cooperation shutdown is required. Already
queued cues can still reconcile under the existing observation flag after hook
deactivation. Rotate the HMAC only through the captain's secret workflow and
update both hooks together.

Preparation verification uses the real Kustomize renderer and the existing
packaged `//build/integration:default_branch_workflows_test` remotely. Production
secret readability, signed live hooks, deployed image/schema, provider access,
routing and recovery are **untested-live** until the captain's rollout receipt.

## PR CI failure wake (#278)

[The runtime contract](../github-ci-wake.md) extends the #140 endpoint. farm01
exposes only that endpoint publicly:

| Piece | Value |
| --- | --- |
| Hostname | `agentboard-hooks.carverauto.dev`, public A record `152.117.116.178` (farm01 router) published by external-dns from the route's target annotation |
| Router | Port-forward `152.117.116.178:443` to the `farm01-gateway` VIP `192.168.7.10:443`. Port 80 is not needed |
| Listener | `farm01-edge/farm01-gateway` section `agentboard-hooks-https` (HTTPS only, routes from namespace `agentboard`), in the private GitOps repo |
| TLS | Certificate `agentboard-hooks` -> Secret `agentboard-hooks-tls` from `carverauto-issuer` (DNS01, Cloudflare); exact-name solver selector |
| Route | [`hooks-httproute.yaml`](../../k8s/overlays/farm01/hooks-httproute.yaml): `POST` to the exact path `/api/v1/hooks/github` only. Anything else gets the Gateway's 404 |
| Secret | The #140 `agentboard-workflow-hook` Secret and mount above |
| Repositories | `carverauto/agentboard`, `carverauto/serviceradar`, `carverauto/serviceradar-commercial` |

Register the webhook on each repository with the four events in
[GitHub settings](../github-ci-wake.md#github-settings) and payload URL
`https://agentboard-hooks.carverauto.dev/api/v1/hooks/github`.

