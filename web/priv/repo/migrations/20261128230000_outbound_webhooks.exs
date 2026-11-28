defmodule Agentboard.Repo.Migrations.OutboundWebhooks do
  use Ecto.Migration

  # Schema 49 (next unused ordinal on main at 3e10085, per coordinator):
  # signed outbound webhook events, per-target deliveries, attempts and replays.
  # Additive only; retained without pruning until a separate retention policy.
  def up do
    execute("""
    CREATE TABLE outbound_webhook_events (
      id uuid PRIMARY KEY,
      type text NOT NULL,
      source_kind text NOT NULL,
      source_id text NOT NULL,
      source_version text NOT NULL,
      occurred_at timestamptz NOT NULL,
      body bytea NOT NULL CHECK (octet_length(body) <= 16384),
      body_sha256 text NOT NULL,
      created_at timestamptz NOT NULL,
      CONSTRAINT outbound_webhook_events_source UNIQUE (type, source_kind, source_id, source_version)
    )
    """)

    execute("""
    CREATE TABLE outbound_webhook_deliveries (
      id uuid PRIMARY KEY,
      event_id uuid NOT NULL REFERENCES outbound_webhook_events(id),
      target_id text NOT NULL,
      target_revision text NOT NULL,
      state text NOT NULL CHECK (state IN ('pending','sending','retry_wait','parked','delivered','dead_letter')),
      reason text,
      claim_generation integer NOT NULL DEFAULT 0,
      claim_token uuid,
      lease_expires_at timestamptz,
      replay_generation integer NOT NULL DEFAULT 0,
      attempts_used integer NOT NULL DEFAULT 0,
      window_started_at timestamptz NOT NULL,
      next_eligible_at timestamptz NOT NULL,
      delivered_at timestamptz,
      created_at timestamptz NOT NULL,
      updated_at timestamptz NOT NULL,
      CONSTRAINT outbound_webhook_deliveries_target UNIQUE (event_id, target_id)
    )
    """)

    execute("""
    CREATE INDEX outbound_webhook_deliveries_due
      ON outbound_webhook_deliveries (next_eligible_at, id)
      WHERE state IN ('pending','retry_wait','sending','parked')
    """)

    execute(
      "CREATE INDEX outbound_webhook_deliveries_state ON outbound_webhook_deliveries (state, created_at, id)"
    )

    execute("""
    CREATE TABLE outbound_webhook_attempts (
      id uuid PRIMARY KEY,
      delivery_id uuid NOT NULL REFERENCES outbound_webhook_deliveries(id),
      sequence integer NOT NULL,
      replay_generation integer NOT NULL,
      claim_generation integer NOT NULL,
      key_id text NOT NULL,
      target_revision text NOT NULL,
      started_at timestamptz NOT NULL,
      finished_at timestamptz,
      outcome text NOT NULL CHECK (outcome IN ('admitted','accepted','retryable','rate_limited','permanent','outcome_unknown')),
      http_status integer,
      next_eligible_at timestamptz,
      CONSTRAINT outbound_webhook_attempts_sequence UNIQUE (delivery_id, sequence)
    )
    """)

    execute("""
    CREATE TABLE outbound_webhook_replays (
      id uuid PRIMARY KEY,
      delivery_id uuid NOT NULL REFERENCES outbound_webhook_deliveries(id),
      actor_id text NOT NULL,
      reason text NOT NULL,
      prior_state text NOT NULL,
      target_revision text NOT NULL,
      replay_generation integer NOT NULL,
      created_at timestamptz NOT NULL
    )
    """)

    execute(
      "CREATE INDEX outbound_webhook_replays_delivery ON outbound_webhook_replays (delivery_id, created_at)"
    )

    execute("UPDATE board_schema SET version=GREATEST(version,49) WHERE id=1")
  end

  def down, do: raise("Retain outbound webhook ledger evidence; use compatible code")
end
