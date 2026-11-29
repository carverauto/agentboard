defmodule Agentboard.OutboundWebhooks.Transport do
  @moduledoc """
  One bounded HTTPS POST pinned to a DNS-admitted address. SNI and certificate
  hostname verification use the configured host; no redirects, proxies or
  insecure fallback. Response bodies are drained up to 4 KiB and discarded.
  Returns `{:ok, status, headers}` or `{:error, sanitized_reason}`.
  """

  @response_limit 4096

  def post(%URI{} = uri, address, headers, body, timeout) do
    deadline = System.monotonic_time(:millisecond) + min(timeout, 10_000)
    host = uri.host
    port = uri.port || 443

    ssl = [
      verify: :verify_peer,
      cacertfile: ca_file(),
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
      timeout: min(timeout, 5_000)
    ]

    # Mint dials IPv4 by default; a pinned IPv6 address needs the inet6 family.
    ssl = if tuple_size(address) == 8, do: Keyword.put(ssl, :inet6, true), else: ssl

    case Mint.HTTP.connect(:https, address, port,
           hostname: host,
           mode: :passive,
           protocols: [:http1],
           transport_opts: ssl,
           max_header_list_size: 16_384
         ) do
      {:ok, conn} ->
        try do
          path = uri.path || "/"
          headers = [{"content-length", Integer.to_string(byte_size(body))} | headers]

          case Mint.HTTP.request(conn, "POST", path, headers, body) do
            {:ok, conn, ref} ->
              receive_response(conn, ref, deadline, %{status: nil, headers: [], bytes: 0})

            {:error, _, _} ->
              {:error, :request}
          end
        after
          Mint.HTTP.close(conn)
        end

      {:error, _} ->
        {:error, :connect}
    end
  end

  defp ca_file do
    case Application.get_env(:agentboard, :outbound_webhooks, [])[:ca_file] do
      path when is_binary(path) and path != "" -> path
      _ -> CAStore.file_path()
    end
  end

  defp receive_response(conn, ref, deadline, acc) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case Mint.HTTP.recv(conn, 0, remaining) do
        {:ok, conn, replies} ->
          case Enum.reduce_while(replies, {:more, acc}, &part(&1, &2, ref)) do
            {:done, acc} -> {:ok, acc.status, acc.headers}
            {:too_large, acc} when is_integer(acc.status) -> {:ok, acc.status, acc.headers}
            {:too_large, _} -> {:error, :too_large}
            {:more, acc} -> receive_response(conn, ref, deadline, acc)
          end

        {:error, _, _, _} ->
          {:error, :receive}
      end
    end
  end

  defp part({:status, ref, code}, {:more, acc}, ref), do: {:cont, {:more, %{acc | status: code}}}

  defp part({:headers, ref, headers}, {:more, acc}, ref),
    do: {:cont, {:more, %{acc | headers: acc.headers ++ headers}}}

  defp part({:data, ref, chunk}, {:more, acc}, ref) do
    bytes = acc.bytes + byte_size(chunk)

    if bytes > @response_limit,
      do: {:halt, {:too_large, acc}},
      else: {:cont, {:more, %{acc | bytes: bytes}}}
  end

  defp part({:done, ref}, {:more, acc}, ref), do: {:halt, {:done, acc}}
  defp part(_, state, _), do: {:cont, state}
end
