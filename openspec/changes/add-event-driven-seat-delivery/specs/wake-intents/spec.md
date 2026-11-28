## ADDED Requirements

### Requirement: Read-only client wake on committed board events
The CLI SHALL provide a one-shot wait that follows the caller's own message and
task watch streams and exits once with a wake record when the caller has an
unread direct message it has not already reported, an unclaimed non-terminal
assigned task, or a newly expired claim. It SHALL report work that is already
pending when it starts or reconnects, SHALL NOT report the same work again in a
later wait that shares its state, and SHALL NOT acknowledge a message or change
a claim.

#### Scenario: A DM reaches an idle Claude seat without a timer
- **WHEN** a peer DM commits while the recipient's wait is running in the background
- **THEN** the wait exits with that message ID and the harness resumes the session
- **AND** the message remains unread until the recipient runs `msg read`

#### Scenario: Work committed while disconnected
- **WHEN** a DM or assignment commits while the wait's stream is down
- **THEN** the reconnect snapshot reports it

#### Scenario: A seat's own claim activity
- **WHEN** the seat claims, renews or updates its own task
- **THEN** no wake is reported

### Requirement: Shared event identity and event-driven wake discovery
The system SHALL correlate native intent and outbound webhook delivery to one
versioned canonical event. Authenticated recipients SHALL receive a wake signal
after durable commit, and reconnect SHALL reconcile eligible pending events
without duplicate native effects.

#### Scenario: A DM reaches an idle seat without scheduled discovery
- **WHEN** a direct message commits for a verified ready recipient
- **THEN** scoped push signals the recipient host, which reserves the durable occurrence and delivers it without waiting for a timer or coordinator nudge
- **AND** explicit received and handled receipts identify the same delivery

#### Scenario: One decision reaches independent destinations
- **WHEN** the server commits a subscribed decision event
- **THEN** webhook retries correlate to the same event ID and HTTP acceptance changes only the external delivery record
- **AND** native receipt state and canonical decision state keep their separate transitions
