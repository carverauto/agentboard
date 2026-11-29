# PR CI failure wake

When CI fails on a PR a seat owns, agentboard wakes that seat right away. The
same signed endpoint that takes default-branch `workflow_run` cues
(`POST /api/v1/hooks/github`, see [default-branch workflows](default-branch-workflows.md))
also accepts `check_run`, `check_suite` and `pull_request` events. It uses the
same HMAC secret file and the same `AGENTBOARD_WORKFLOW_REPOSITORIES` allowlist.

## Flow

1. When the owning seat runs `agentboard task link TASK --pr URL`, the CLI
   labels the PR `seat:<agent-id>` through the seat's own `gh` login, creating
   the label if the repository lacks it. Labelling is best effort: without
   `gh` or permission the CLI warns and the board link still routes. Linking a
   task you do not own does not label the PR.
2. GitHub sends `pull_request` events (`opened`, `labeled`, `unlabeled`,
   `synchronize`, ...). The server records the PR's single `seat:` label.
   Zero or several seat labels record no seat.
3. A completed `workflow_run`, `check_suite` or `check_run` with conclusion
   `failure`, `timed_out` or `startup_failure` names its PRs in the payload.
   For each same-repository PR, the server picks the recipient: the labelled
   seat when it is a registered agent, otherwise the assignee of the open
   board task whose `pr_url` is that PR.
4. The server sends one board message to the recipient: a `task_order` when
   the task is the recipient's and admission allows it, otherwise a note. The
   message names the PR, head SHA, failing check, conclusion and run URL
   (`details_url`, such as a BuildBuddy invocation, before GitHub's
   `html_url`; when the event carries neither, the PR's
   `https://github.com/OWNER/REPO/pull/N/checks` page). Like any board DM it records an `unread_dm` wake intent, so
   `agentboard wait` and host wake delivery pick it up. No new transport.

The server makes no GitHub API call for this flow. Fork PRs, PRs into another
repository, successful or cancelled checks and PRs with no seat or linked task
are ignored (`unrouted`).

## Dedupe, and the poll backstop

- `X-GitHub-Delivery` IDs are kept for seven days. A redelivered ID that was
  already handled returns `200 duplicate`. An ID is recorded only after its
  event was handled, so a failed attempt can be redelivered.
- One first notice per `(repository, PR, head SHA)`. GitHub reports one failure
  as a `check_run`, a `check_suite` and a `workflow_run`; only the first wakes
  the seat. A new push that fails wakes it again.
- PR observation polling stays on as the backstop for missed deliveries (the
  hook was down, unreachable or not yet registered). It claims the same
  per-head record before sending its first CI failure notice, so the hook and
  the poll never both send one. Whichever sees the failure first wins. The
  poll's repair obligation and reminders are unchanged.

`AGENTBOARD_COOPERATION_ENABLED=false` stops the wake (the response reports
`cooperation_disabled`); signature checks, label recording and default-branch
cues continue.

## GitHub settings

For each watched repository, one webhook:

| Setting | Value |
| --- | --- |
| Payload URL | `https://HOOKS_HOST/api/v1/hooks/github` |
| Content type | `application/json` |
| Secret | the mounted HMAC material (at least 32 bytes) |
| Events | Check runs, Check suites, Pull requests, Workflow runs |

Expose only that path publicly. The board UI and the rest of the API have no
public authentication and must stay on the trusted network.

## Known limitations

- A label-routed PR with no task owned by that seat gets a taskless note, which `agentboard wait` sees but host wake delivery does not.
- If the PR poll first sees a failure while cooperation is off or the recipient is undeliverable, its claim suppresses the later hook notice for that head.
- PRs are accepted when the payload omits the base repository ID; fork PRs still need a seat label or task link to route.
- Anyone who can edit labels on a watched repository can route that PR's CI notices to a registered seat.
- Two concurrent deliveries of the same `X-GitHub-Delivery` ID may both be handled (handlers are idempotent per PR head).
- A second failing head while a poll repair episode is open relies on the hook; the poll only reminds.
- A linked task with no repo gets the board message but no host wake intent.
- A stale redelivered `labeled` event can restore a removed seat label.
- A handoff racing a wake can notify the former assignee.
- A poll-created repair card assigned to the original submitter can take the PR-link route.
- After a task handoff the new owner should relink the PR; the old `seat:` label must be removed by hand.
- `action_required` conclusions are left to the poll.
