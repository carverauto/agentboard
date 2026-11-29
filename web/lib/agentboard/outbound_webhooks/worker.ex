defmodule Agentboard.OutboundWebhooks.Worker do
  @moduledoc "One delivery UUID per job; the ledger owns attempts and fencing."
  use Oban.Worker,
    queue: :outbound_webhooks,
    max_attempts: 3,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      states: [:available, :scheduled, :retryable]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}}) do
    _ = Agentboard.OutboundWebhooks.dispatch(id)
    :ok
  end
end
