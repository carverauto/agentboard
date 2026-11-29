# Proposal verification

Baseline: `3e10085f94bb31d388630d2efd2ce0169040ba3f` (`origin/main` fetched before branch creation). This change is design/documentation only. No source code, migration, production configuration, deployment or secret provisioning is included. No runtime transport or receiver behavior has been implemented or tested.

- `openspec validate add-outbound-signed-webhooks --strict`: passed.
- Archify architecture validation/delivery: all nine deterministic artifact checks passed; showcase composition has zero errors and warnings.
- Delivered source SHA-256: `e9dbf655987b6201c6986addbcebbab9667ef7601f6fc2697cb65d8d01a0c8a6`.
- Delivered Archify HTML SHA-256: `86e3be0be8dd1ba8a86727576b2dcf466db9b9c8804adb27e6f7d390e4891ebd`.
- Archify automated browser evidence: passed containment at 1440×900, 1600×1000, 1920×1080 and 2048×1320; light/dark captures and supported viewer interactions are recorded in `docs/architecture/outbound-webhooks.visual-check.json`. Automated evidence is separate from perceptual review.
- Perceptual review: inspected large light architecture and wide/narrow dark proposal captures; main flow, typography, labels and cards are legible. Final architecture differs from the first inspected frame only in the clarified mounted-key sublabel; final browser captures retain the final artifact hash.
- Portable OpenSpec: Lavish export reported zero unresolved local assets and notices; embeds proposal, design, tasks, both requirement deltas and the associated SVG. Uses the product theme from `web/assets/app.css`. No interactive review session was opened: canonical approval goes through the board.
- Portable proposal browser containment: all five sections expanded, `scrollWidth == innerWidth` at actual widths 500 and 1440. Chrome's requested 390px window resolved to 500px, so 390px containment is not claimed. Long-document vertical scrolling is intentional.
- Existing source and peer boundary evidence: decision and policy transactions, accepted PR/CI observation seams, #186 sections 5–7, and native Codex proof Context 473. External HTTP receipt is separate from native delivery/handling receipts.

## Review corrections (decision e54a1634, option 1)

The native proposal review parked seven findings; the captain authorized all seven with the proposed defaults. Applied: (1) trusted-root key reader that accepts Kubernetes Secret projected mounts and rejects symlink escapes; (2) every admitted send, including unknown/crash outcomes, consumes the ten-send budget and a confirmed 2xx wins over exhaustion; (3) captain-only board-wide ledger/readiness and replay in v1; (4) all history retained with no pruning until a separate retention policy; (5) coordinator executor recovery removed from transport scope; (6) this verification section embedded in the portable review; (7) payload placeholders escaped in the portable review. The payload also now projects the shared #276 envelope (`schema_version`, `id`, `type`, `occurred_at`, `source{kind,id,version}`, separate `refs`/`links`). Signing now uses the plain Stripe-compatible `<t>.<raw body>` input after the coordinator confirmed its Grok Bot verifier supports only that format; the event ID stays bound through the signed body. The corrections were taken over from the retired Codex seat and applied by the Claude seat on its own branch from `5c7f2310`.

Remote product tests are not applicable to a proposal-only diff and have not been run. The implementation task list requires remote executable API/PostgreSQL/HTTPS receiver proof before readiness. Native publication/current-head CI evidence, document viewer URLs and captain approval are tracked on the board/PR; their absence is not a pass.

Isolation STOP remains mandatory before every future edit/ship: `pwd -P` and `git rev-parse --show-toplevel` must equal `AGENTBOARD_SEAT_WORKTREE`, and `agentboard seat check agentboard-outbound-signed-webhooks` must pass. Primary/source/foreign/missing/mismatched cwd means STOP. Retain the owning seat's task-bound lease through review and green CI; no merge or deployment authority is granted.
