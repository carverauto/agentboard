# Tasks

Proposal first; no schema ordinal, product implementation, deployment or provisioning is claimed by this change. Each implementation slice is a separate reviewable PR. Only the captain merges.

## 1. Proposal and shared boundary

- [x] 1.1 Verify the assigned task and exact leased slot; apply recovery decision 36dcbeb9 and pass canonical seat check without acquiring another lease.
- [x] 1.2 Inspect decision, policy, PR/CI and #186 source contracts; draft this separate outbound HTTP proposal with exact wire and retry policies.
- [x] 1.3 Validate OpenSpec, deliver Archify and portable proposal review, upload immutable board documents, and request captain approval of the bounded implementation plan and defaults (decision e54a1634, option 1).
- [x] 1.3a Apply the seven approved review corrections and align the payload with the shared #276 envelope.
- [ ] 1.4 After approval, reserve an unused schema ordinal with the coordinator and confirm source/triage interface ownership; keep unsupported producer dependencies explicit.

## 2. First implementation PR: decisions and shared transport

- [ ] 2.1 Add audited event/delivery/attempt/replay resources, uniqueness and additive migration; prove rollback/concurrency/fresh and upgrade behavior remotely.
- [ ] 2.2 Implement validated default-off target/file configuration, trusted-root key reading that accepts Kubernetes Secret projected mounts and rejects symlink escapes, dangling or looping links, non-regular and group/world-writable files, readiness, pause, exact revision binding and safe HTTPS/DNS pinning; no provisioning.
- [ ] 2.3 Capture decision.created, decision.answered and policy-backed decision.escalated in canonical transactions, including promotion and policy answers; prove retry dedup remotely.
- [ ] 2.4 Implement fenced Oban admission/result, stable-body signing, ten-admitted-send/24-hour retry policy (unknown outcomes consume budget; a confirmed 2xx wins over exhaustion), bounded recovery sweep and retained dead letters; prove loss/stale-job/multi-target behavior remotely.
- [ ] 2.5 Add captain-only non-consuming ledger/readiness and exact-ID captain replay API/admin surfaces behind the existing captain boundary, with all history retained (no pruning); document rotation and receiver contract with an independently tested example.
- [ ] 2.6 Run affected remote tests and no-mistakes; maintain fresh-base publication proof, immediate task PR link, current-head green CI, and updated portable documentation. Do not mark all #153 complete here.

## 3. Remaining producers on the same transport

- [ ] 3.1 Add canonical PR merge/conflict-episode and default-branch CI-failure capture; prove stable polls/retries/stale observations do not duplicate events remotely.
- [ ] 3.2 Integrate #186 typed judgment Message-ID enqueue only after its generic-wake election and uncertainty fences are proved. Routine/unclassified coordinator DMs emit no judgment event. Prove reserve-versus-enqueue races remotely.
- [ ] 3.3 Connect coordinator.missed only to the approved companion liveness episode; report unsupported until the producer contract exists.
- [ ] 3.4 Assess optional blocker/claim-expiry adapters against exact source identity and existing delivery election. Do not infer scope or create a second wake owner.

## 4. Captain-held rollout

- [ ] 4.1 After reviewed PR/green CI, file deployment plus production URL/key-provisioning decision with exact commit and supported event matrix. Never deploy, provision, tag or merge from this seat.
- [ ] 4.2 Separately approved live test proves receiver dedup, key rotation, response loss, dead-letter replay and separate handling receipts; keep coordinator sweeps until an explicit cutover decision.
- [ ] 4.3 Retain lease through review/CI; return it with pinned Treehouse only after work is preserved and task cleanup is authorized. Never force-return or allocate another task first.
