defmodule Agentboard.OutboundWebhooks.Signature do
  @moduledoc """
  Stripe-compatible `t=<unix>,v1=<hex>` header: HMAC-SHA256 over
  `<timestamp>.<raw body>`. The event ID is bound through the signed body; the
  key ID and event ID headers are informational.
  """

  @tolerance 300

  def header(key, body, timestamp) when is_integer(timestamp),
    do: "t=#{timestamp},v1=" <> hex(key, body, timestamp)

  defp hex(key, body, timestamp) do
    :crypto.mac(:hmac, :sha256, key, [Integer.to_string(timestamp), ".", body])
    |> Base.encode16(case: :lower)
  end

  @doc "Receiver-side check used by tests and the documented example."
  def verify(key, body, header, now) do
    with [{"t", t}, {"v1", v1}] <- parse(header),
         {timestamp, ""} <- Integer.parse(t),
         true <- abs(now - timestamp) <= @tolerance,
         {:ok, given} <- Base.decode16(v1, case: :lower),
         32 <- byte_size(given),
         {:ok, expected} <- Base.decode16(hex(key, body, timestamp), case: :lower) do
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
