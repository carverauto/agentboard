defmodule Agentboard.OutboundWebhooks.Config do
  @moduledoc """
  Default-off operator configuration for signed outbound webhooks.

  Inputs (runtime env): `AGENTBOARD_OUTBOUND_WEBHOOKS_ENABLED` (capture),
  `AGENTBOARD_OUTBOUND_WEBHOOKS_PAUSED` (dispatch admission, default true),
  `AGENTBOARD_OUTBOUND_WEBHOOK_TARGETS_FILE` (bounded JSON manifest) and
  `AGENTBOARD_OUTBOUND_WEBHOOK_SECRETS_DIR` (the one trusted key root). The
  manifest carries no key bytes; contents are never logged. A validated
  manifest is cached by file identity so a ConfigMap edit becomes a new revision.
  """

  @events ~w(decision.created decision.answered decision.escalated pr.merged pr.conflicted ci.failed_on_main coordinator.missed)
  @supported ~w(decision.created decision.answered decision.escalated)
  @max_targets 8
  @max_manifest 65_536
  @target_id ~r/\A[a-z][a-z0-9-]{0,31}\z/
  @key_id ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/

  def events, do: @events
  def supported_events, do: @supported

  def settings, do: Application.get_env(:agentboard, :outbound_webhooks, [])
  def enabled?, do: Keyword.get(settings(), :enabled, false) == true
  def paused?, do: Keyword.get(settings(), :paused, true) != false
  def secrets_dir, do: Keyword.get(settings(), :secrets_dir)

  @doc "Targets subscribed to `type` when capture is enabled; `{:error, code}` when enabled but invalid."
  def subscribed(type) do
    if enabled?() do
      with {:ok, targets} <- targets(),
           do: {:ok, Enum.filter(targets, &(type in &1.events))}
    else
      {:ok, []}
    end
  end

  def targets do
    with path when is_binary(path) and path != "" <- Keyword.get(settings(), :targets_file),
         {:ok, %File.Stat{type: :regular, size: size, mtime: mtime, inode: inode}}
         when size <= @max_manifest <- File.stat(path, time: :posix) do
      cache = {__MODULE__, path}
      identity = {size, mtime, inode}

      case :persistent_term.get(cache, nil) do
        {^identity, result} ->
          result

        _ ->
          result = with {:ok, raw} <- File.read(path), do: parse(raw)
          :persistent_term.put(cache, {identity, result})
          result
      end
    else
      nil -> {:error, "targets_unconfigured"}
      "" -> {:error, "targets_unconfigured"}
      {:ok, %File.Stat{}} -> {:error, "manifest_invalid"}
      {:error, _} -> {:error, "manifest_unavailable"}
    end
  end

  def parse(raw) when is_binary(raw) do
    with {:ok, %{"targets" => list} = doc} when map_size(doc) == 1 and is_list(list) <-
           Jason.decode(raw),
         true <- length(list) in 1..@max_targets or {:error, "target_count"},
         {:ok, targets} <- collect(list),
         true <- unique?(Enum.map(targets, & &1.id)) or {:error, "duplicate_target"} do
      {:ok, targets}
    else
      {:error, code} when is_binary(code) -> {:error, code}
      _ -> {:error, "manifest_invalid"}
    end
  end

  defp collect(list) do
    Enum.reduce_while(list, {:ok, []}, fn entry, {:ok, acc} ->
      case target(entry) do
        {:ok, t} -> {:cont, {:ok, acc ++ [t]}}
        error -> {:halt, error}
      end
    end)
  end

  defp target(
         %{
           "id" => id,
           "url" => url,
           "events" => events,
           "key_id" => key_id,
           "secret_file" => file
         } = t
       )
       when map_size(t) == 5 and is_binary(id) and is_binary(url) and is_list(events) and
              is_binary(key_id) and is_binary(file) do
    cond do
      not Regex.match?(@target_id, id) ->
        {:error, "target_id_invalid"}

      not Regex.match?(@key_id, key_id) ->
        {:error, "key_id_invalid"}

      events == [] or not Enum.all?(events, &is_binary/1) or not unique?(events) ->
        {:error, "events_invalid"}

      Enum.any?(events, &(&1 not in @events)) ->
        {:error, "event_unknown"}

      Enum.any?(events, &(&1 not in @supported)) ->
        {:error, "event_unsupported"}

      not secret_path?(file) ->
        {:error, "secret_file_invalid"}

      true ->
        with {:ok, uri} <- Agentboard.OutboundWebhooks.Destination.parse(url) do
          events = Enum.sort(events)

          {:ok,
           %{
             id: id,
             uri: uri,
             events: events,
             key_id: key_id,
             secret_file: file,
             revision: revision(id, url, events, key_id, file)
           }}
        end
    end
  end

  defp target(_), do: {:error, "target_invalid"}

  defp secret_path?(file) do
    root = secrets_dir()

    is_binary(root) and root != "" and Path.type(file) == :absolute and
      String.starts_with?(Path.expand(file), Path.expand(root) <> "/")
  end

  # The digest covers every routing input; ledger rows store only id + digest.
  defp revision(id, url, events, key_id, file) do
    :crypto.hash(:sha256, Jason.encode!([id, url, events, key_id, file]))
    |> Base.encode16(case: :lower)
  end

  defp unique?(list), do: length(Enum.uniq(list)) == length(list)

  @doc "Sanitized readiness: no URLs, paths or key material."
  def readiness do
    base = %{
      "enabled" => enabled?(),
      "paused" => paused?(),
      "supported_events" => @supported,
      "unsupported_events" => @events -- @supported
    }

    case if(enabled?(), do: targets(), else: {:ok, []}) do
      {:ok, targets} ->
        Map.merge(base, %{
          "status" => if(enabled?(), do: "ready", else: "disabled"),
          "targets" =>
            Enum.map(targets, fn t ->
              signing =
                case Agentboard.OutboundWebhooks.KeyFile.read(t.secret_file, secrets_dir()) do
                  {:ok, _} -> "ready"
                  {:error, code} -> Atom.to_string(code)
                end

              %{
                "id" => t.id,
                "revision" => t.revision,
                "key_id" => t.key_id,
                "events" => t.events,
                "signing" => signing
              }
            end)
        })

      {:error, code} ->
        Map.merge(base, %{"status" => "invalid", "reason" => code, "targets" => []})
    end
  end
end
