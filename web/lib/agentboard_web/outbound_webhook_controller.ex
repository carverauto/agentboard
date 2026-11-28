defmodule AgentboardWeb.OutboundWebhookController do
  @moduledoc """
  Captain-only, non-consuming outbound webhook readiness and ledger reads plus
  exact-ID replay. Board-wide rows reveal captain-gate timing and targets, so
  no seat, worker or helper credential can read them in v1.
  """
  use Phoenix.Controller, formats: [:json]
  alias Agentboard.{Captain, OutboundWebhooks}
  alias Agentboard.OutboundWebhooks.Config

  def readiness(conn, _), do: captain(conn, fn -> {:ok, Config.readiness()} end)
  def deliveries(conn, params), do: captain(conn, fn -> OutboundWebhooks.deliveries(params) end)
  def attempts(conn, %{"id" => id}), do: captain(conn, fn -> OutboundWebhooks.attempts(id) end)

  def replay(conn, _),
    do: captain(conn, fn -> OutboundWebhooks.replay("captain", conn.body_params) end)

  defp captain(conn, fun) do
    result =
      if Captain.authorized?(Captain.authenticate_header(conn)),
        do: fun.(),
        else: {:error, "forbidden", "Verified captain capability required"}

    conn
    |> put_resp_header("cache-control", "no-store")
    |> AgentboardWeb.APIController.reply(result)
  end
end
