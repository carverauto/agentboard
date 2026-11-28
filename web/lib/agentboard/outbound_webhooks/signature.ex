defmodule Agentboard.OutboundWebhooks.Signature do
  @moduledoc """
  Stripe-style `t=<unix>,v1=<hex>` header over
  `<timestamp>.<key_id>.<event_id>.<raw body>`. Binding the key ID and event ID
  extends Stripe's `timestamp.body` input; only the header layout is Stripe's.
  """

  @tolerance 300

  def header(key, key_id, event_id, body, timestamp) when is_integer(timestamp) do
    "t=#{timestamp},v1=" <> hex(key, key_id, event_id, body, timestamp)
  end

  defp hex(key, key_id, event_id, body, timestamp) do
    :crypto.mac(:hmac, :sha256, key, [Integer.to_string(timestamp), ".", key_id, ".", event_id, ".", body])
    |> Base.encode16(case: :lower)
  end

  @doc "Receiver-side check used by tests and the documented example."
  def verify(key, key_id, event_id, body, header, now) do
    with [{"t", t}, {"v1", v1}] <- parse(header),
         {timestamp, ""} <- Integer.parse(t),
         true <- abs(now - timestamp) <= @tolerance,
         {:ok, given} <- Base.decode16(v1, case: :lower),
         32 <- byte_size(given),
         {:ok, expected} <- Base.decode16(hex(key, key_id, event_id, body, timestamp), case: :lower) do
      :crypto.hash_equals(given, expected)
    else
      _ -> false
    end
  end

  defp parse(header) when is_binary(header) do
    header
    |> String.split(",")
    |> Enum.map(fn part ->
      case String.split(part, "=", parts: 2) do
        [k, v] -> {k, v}
        _ -> {:invalid, part}
      end
    end)
  end

  defp parse(_), do: []
end
