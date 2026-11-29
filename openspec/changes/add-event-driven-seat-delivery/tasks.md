# Tasks

All Bazel calls use `./scripts/bazel` / `--config=remote`. No task authorizes
deployment, credential provisioning or activation; those are separate captain
decisions.

## 1. Client wake and boundaries

- [x] 1.0 Add read-only `agentboard wait` on the existing watch streams with reported-wake state, reconnect reconciliation and skill guidance for harnesses that resume on background-command exit; test pending, live, reconnect, repeat and read-only cases with a fixture server.
- [ ] 1.1 Reconcile event fields and source names with #153 and the existing wake ledger.
- [ ] 1.2 Prove disposable native resume and delivery on AGY ACP, Gemini ACP, Claude adapter/Channels and Codex app-server. Record readiness per installed profile.
- [ ] 1.3 Prove or explicitly classify in-place adoption for each current interactive session type, including busy and approval cases.

## 2. Implement and validate

- [ ] 2.1 Connect scoped post-commit wake signals to durable reconnect reconciliation.
- [ ] 2.2 Add managed launcher and verified binding/restart recovery with protected credentials.
- [ ] 2.3 Add read-only adoption discovery and opt-in enrollment through qualified native ingress.
- [ ] 2.4 Verify one cross-seat DM with exact receipts and no scheduled discovery, and a `decision.created` webhook on the same event contract.
- [ ] 2.5 Test duplicate, disconnect, busy and changed-session cases remotely. Document rollout and rollback before requesting production activation.
