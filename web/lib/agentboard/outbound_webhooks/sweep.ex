defmodule Agentboard.OutboundWebhooks.Sweep do
  @moduledoc "Minute-scale bounded repair of due deliveries and lost leases."
  use Oban.Worker, queue: :outbound_webhooks, max_attempts: 1, unique: [period: 50]

  @impl Oban.Worker
  def perform(_job) do
    _ = Agentboard.OutboundWebhooks.sweep()
    :ok
  end
end
