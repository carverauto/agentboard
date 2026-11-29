## ADDED Requirements

### Requirement: Managed seats provision, bind and recover through one launcher
The launcher SHALL verify task checkout, credential scope and exact native
session before dispatch. Recovery SHALL resume the retained conversation or
report a specific failure while preserving pending and uncertain deliveries.

#### Scenario: Managed worker restarts during delivery
- **WHEN** the launcher or native process exits after a submission may have occurred
- **THEN** recovery verifies the old session is still current or resumes the retained conversation under a new generation
- **AND** the system reconciles the previous attempt before any retry

### Requirement: Existing sessions adopt in place
An existing interactive session SHALL be enrolled in place only through a
verified native ingress. The adoption check SHALL preserve the open session,
checkout and in-flight work even when delivery readiness is unavailable.

#### Scenario: Existing session lacks guarded ingress
- **WHEN** enrollment cannot verify an exact recipient and safe native boundary
- **THEN** the session remains running and the seat can use explicit check-in
- **AND** automatic delivery remains unavailable for that binding
