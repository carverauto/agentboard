# PR CI failure wake

GitHub webhooks let Agentboard notify a seat of a failing PR before the next poll. The
same signed endpoint that takes default-branch `workflow_run` cues
(`POST /api/v1/hooks/github`, see [default-branch workflows](default-branch-workflows.md))
also accepts `check_run`, `check_suite` and `pull_request` events. It uses the
same HMAC secret file and the same `AGENTBOARD_WORKFLOW_REPOSITORIES` allowlist.

## Flow

1. When the owning seat runs `agentboard task link TASK --pr URL`, the CLI
   applies `seat:<agent-id>` to a PR linked with a canonical GitHub URL
   (`https://github.com/OWNER/REPO/pull/N`) through the seat's own `gh` login, creating
   the label if the repository lacks it. Labelling is best effort: without
   `gh` or permission the CLI warns and the board link still routes. Linking a
   task you do not own does not label the PR.
2. GitHub sends `pull_request` events (`opened`, `reopened`, `labeled`,
   `unlabeled`, `synchronize`). The server records the PR's single `seat:` label.
   Zero or several seat labels record no seat.
3. A completed `workflow_run`, `check_suite` or `check_run` with conclusion
   `failure`, `timed_out` or `startup_failure` names its PRs in the payload.
   For each PR that passes the payload filter, the server prefers the labelled
   seat if it is registered and has not retired. The server considers the
   most recently updated nonterminal, assigned board task linked to the PR.
   If the label does not resolve, that task's assignee is the fallback,
   subject to the same registration and retirement checks.
4. The server sends one board message to the recipient: a `task_order` when
   the task is the recipient's and admission allows it, otherwise a note. The
   message names the PR, abbreviated head SHA, check or workflow name (app
   name or event type when the payload has no name), conclusion and run URL
   (`details_url`, such as a BuildBuddy invocation, before GitHub's
   `html_url`; when the event carries neither, the PR's
   `https://github.com/OWNER/REPO/pull/N/checks` page). `agentboard wait` picks up
   the board message. Host wake delivery uses the existing `unread_dm` intent
   when the attached task supplies a valid repository.

The PR wake path makes no GitHub API calls. It skips PRs whose payload names a
foreign base repository ID. A failure without an addressable recipient returns
`unrouted`.

## Dedupe, and the poll backstop

- `X-GitHub-Delivery` IDs are kept for seven days. A redelivered ID that was
  already handled returns `200 duplicate`. An ID is recorded only after its
  event was handled, so a failed attempt can be redelivered. A request without
  a delivery ID is still processed.
- One shared first-notice claim per `(repository, PR, head SHA)`. GitHub
  reports one failure through multiple event types. Inspect every failing
  check on the head when the first notice arrives. A subsequent head can
  receive its own notice.
- PR observation polling stays on as the backstop for missed deliveries (the
  hook was down, unreachable or not yet registered). It claims the same
  per-head record when opening a repair episode. An existing hook claim
  suppresses the poll's initial capture for a head without a resolved episode.
  Repair obligations and reminders follow the existing poll rules. A new
  poll episode can send a notice for the same head if that head already has
  a resolved obligation.

The shared endpoint requires `AGENTBOARD_PR_OBSERVATION_ENABLED=true`.
With observation enabled, `AGENTBOARD_COOPERATION_ENABLED=false` stops the
PR wake (the response reports `cooperation_disabled`). Signature checks,
label recording and default-branch cues continue.

## GitHub settings

For each watched repository, one webhook:

| Setting | Value |
| --- | --- |
| Payload URL | `https://HOOKS_HOST/api/v1/hooks/github` |
| Content type | `application/json` |
| Secret | the mounted HMAC material (at least 32 bytes) |
| Events | Check runs, Check suites, Pull requests, Workflow runs |
| SSL verification | Enabled |

Expose only that path publicly, on its own Gateway or address, not on a
gateway that also serves private hostnames. The board UI and the rest of the
API have no public authentication and must stay on the trusted network.

## Known limitations

- A label-routed PR with no task owned by that seat gets a taskless note, which `agentboard wait` sees but host wake delivery does not.
- If the PR poll first sees a failure while cooperation is off or the recipient is undeliverable, its claim suppresses the later hook notice for that head.
- PRs are accepted when the payload omits the base repository ID; fork PRs still need a seat label or task link to route.
- Anyone who can edit labels on a watched repository can route that PR's CI notices to a registered seat.
- Two concurrent deliveries of the same `X-GitHub-Delivery` ID may both be handled. The per-head claim still prevents a second PR failure notice.
- A second failing head while a poll repair episode is open relies on the hook; the poll only reminds.
- A linked task with no repo gets the board message but no host wake intent.
- A stale redelivered `labeled` event can restore a removed seat label.
- A handoff racing a wake can notify the former assignee.
- A poll-created repair card assigned to the original submitter can take the PR-link route.
- After a task handoff the new owner should relink the PR; the old `seat:` label must be removed by hand.
- `action_required` conclusions are left to the poll.
- If a hook sent the first notice, a worker that enrolls (bootstrap) during that open poll episode can receive the poll's notice too.
- A closed-then-reopened PR or an explicit repair disposition on the same head also counts as recovered and re-notifies.
