## ADDED Requirements

### Requirement: Canonical decision producers first
The first implementation SHALL emit decision.created on new request/promotion, decision.answered on first canonical answer including policy answers, and decision.escalated only for an immutable escalated policy evaluation. Exact operation retries SHALL reuse existing occurrences. Acknowledgement SHALL NOT emit another answer or imply coordinator handling.

#### Scenario: Policy answers a request
- **WHEN** an approved policy applies a canonical answer
- **THEN** exactly one logical decision.answered event is captured using the same contract as a captain answer

#### Scenario: Unmatched policy evaluation
- **WHEN** a canonical policy evaluation records escalation
- **THEN** its immutable ledger identity keys decision.escalated without exposing findings or question prose

### Requirement: Source-fenced remaining producers
Remaining v1 adapters SHALL use accepted PR merged/conflict episodes and default-branch CI run attempts. coordinator.missed SHALL require a durable companion liveness episode. The system SHALL expose missing producers as unsupported and SHALL NOT manufacture events from raw webhook cues, repeated polling, heartbeat guesses or note text.

#### Scenario: Stale PR observation
- **WHEN** a rejected stale observation claims a merge or conflict
- **THEN** it emits no outbound event

#### Scenario: Liveness producer absent
- **WHEN** coordinator.missed has no supported canonical episode source
- **THEN** readiness reports unsupported and no active delivery guarantee is claimed

### Requirement: Single coordinator escalation channel
The #186 adapter SHALL emit coordinator.judgment_required only for an explicitly classified active needs_judgment or captain_addressed Message ID after canonical source/channel election. Routine or unclassified DMs SHALL emit zero judgment events. Existing accepted/uncertain generic wakes SHALL block migration until their owner proves non-submission; transport receipt SHALL NOT acknowledge the source.

#### Scenario: Routine coordinator DM
- **WHEN** a coordinator receives a routine status or next-work message
- **THEN** no coordinator judgment webhook is created

#### Scenario: Existing uncertain native delivery
- **WHEN** a judgment source already has an uncertain generic wake attempt
- **THEN** outbound admission remains blocked pending owner reconciliation rather than creating a second delivery channel

### Requirement: Separate implementation and activation authority
Implementation SHALL proceed through bounded reviewed slices with remote tests. Deployment, production endpoint/key provisioning and retiring polling/native owners SHALL require separate captain authority. Every delivery note SHALL distinguish supported events, transport acceptance, coordinator handling, remote test evidence and live-untested behavior.

#### Scenario: First PR is green
- **WHEN** the decision-only transport PR passes remote validation and current-head CI
- **THEN** deployment/provisioning is requested separately and remaining producer work is still reported unfinished
