defmodule Agentboard.OutboundWebhooks.Destination do
  @moduledoc """
  Exact HTTPS destinations with per-attempt DNS admission. Every resolved
  address must be public; the connection is pinned to one validated address
  while SNI and certificate verification keep the configured hostname.
  """
  import Bitwise

  def parse(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil} = uri}
      when is_binary(host) and host != "" ->
        cond do
          String.length(url) > 2048 -> {:error, "url_invalid"}
          String.contains?(host, "%") -> {:error, "url_invalid"}
          literal_unsafe?(host) -> {:error, "destination_unsafe"}
          true -> {:ok, %{uri | path: if(uri.path in [nil, ""], do: "/", else: uri.path)}}
        end

      _ ->
        {:error, "url_invalid"}
    end
  end

  defp literal_unsafe?(host) do
    case :inet.parse_address(String.to_charlist(String.trim(host, "[") |> String.trim("]"))) do
      {:ok, ip} ->
        not public?(ip)

      _ ->
        String.downcase(host) in ["localhost", "localhost."] or
          String.ends_with?(String.downcase(host), ".localhost")
    end
  end

  @doc "Resolve with the injected resolver and admit only when every address is public."
  def admit(host, resolver \\ &resolve/1) do
    case resolver.(host) do
      {:ok, [_ | _] = addresses} ->
        if Enum.all?(addresses, &public?/1),
          do: {:ok, hd(addresses)},
          else: {:error, "destination_unsafe"}

      _ ->
        {:error, "dns_failed"}
    end
  end

  def resolve(host) do
    charlist = String.to_charlist(host)

    case :inet.parse_address(charlist) do
      {:ok, ip} ->
        {:ok, [ip]}

      _ ->
        {:ok, addrs(charlist, :inet) ++ addrs(charlist, :inet6)}
    end
  end

  defp addrs(host, family) do
    case :inet.getaddrs(host, family) do
      {:ok, list} -> list
      _ -> []
    end
  end

  # IPv4
  def public?({a, b, c, _d} = ip) when tuple_size(ip) == 4 do
    not (a == 0 or a == 10 or a == 127 or a >= 224 or
           (a == 100 and b >= 64 and b <= 127) or
           (a == 169 and b == 254) or
           (a == 172 and b >= 16 and b <= 31) or
           (a == 192 and b == 168) or
           (a == 192 and b == 0 and c in [0, 2]) or
           (a == 198 and b in [18, 19]) or
           (a == 198 and b == 51 and c == 100) or
           (a == 203 and b == 0 and c == 113))
  end

  # IPv6, including IPv4-mapped/compatible forms and NAT64 well-known prefix.
  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: public?(v4(hi, lo))
  def public?({0, 0, 0, 0, 0, 0, hi, lo}) when hi != 0 or lo > 1, do: public?(v4(hi, lo))
  def public?({0x64, 0xFF9B, 0, 0, 0, 0, hi, lo}), do: public?(v4(hi, lo))

  def public?({w1, _, _, _, _, _, _, _} = ip) when tuple_size(ip) == 8 do
    not (ip == {0, 0, 0, 0, 0, 0, 0, 0} or ip == {0, 0, 0, 0, 0, 0, 0, 1} or
           (w1 &&& 0xFE00) == 0xFC00 or
           (w1 &&& 0xFFC0) == 0xFE80 or
           (w1 &&& 0xFFC0) == 0xFEC0 or
           (w1 &&& 0xFF00) == 0xFF00 or
           (w1 == 0x64 and elem(ip, 1) == 0xFF9B and elem(ip, 2) == 1) or
           (w1 == 0x2001 and elem(ip, 1) == 0x0DB8))
  end

  def public?(_), do: false

  defp v4(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}
end
