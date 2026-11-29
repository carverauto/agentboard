defmodule Agentboard.OutboundWebhooks do
  @moduledoc """
  Signed outbound webhooks (#153): atomic capture, fenced delivery ledger,
  bounded retries, captain-only reads and exact-ID replay.

  Capture runs inside the canonical source transaction and only writes rows and
  an Oban job. HTTP and signing run later in `dispatch/1`, outside any source
  lock. The ledger, not the Oban schedule, owns attempts: every admitted send
  consumes budget (including outcome-unknown), and a confirmed 2xx always wins.
  """
  require Logger
  alias Agentboard.Repo
  alias Agentboard.OutboundWebhooks.{Config, Destination, KeyFile, Signature, Transport}

  @max_sends 10
  @window_seconds 24 * 3600
  @lease_seconds 60
  @park_retry_seconds 300
  @max_body 16_384
  @page_max 100

  def max_sends, do: @max_sends

  # ---------------------------------------------------------------- capture

  @doc """
  Capture one canonical occurrence. Must run inside the source transaction.
  `source` is `%{kind:, id:, version:}`; `refs` holds public IDs only.
  Returns `:ok` (nothing subscribed) or `{:ok, event_id}`. Persistence failure
  raises, rolling back the source mutation.
  """
  def capture(type, source, refs, occurred_at, summary) do
    unless Repo.in_transaction?(),
      do: raise(ArgumentError, "capture requires the source transaction")

    case Config.subscribed(type) do
      {:ok, []} ->
        :ok

      {:ok, targets} ->
        persist(type, source, refs, occurred_at, summary, targets)

      {:error, code} ->
        # Enabled but invalid configuration is a readiness failure, never a silent lossy mode.
        Logger.warning("outbound webhook capture skipped: #{code}")
        :ok
    end
  end

  defp persist(type, source, refs, occurred_at, summary, targets) do
    version = to_string(source.version)
    event_id = event_id(type, source.kind, source.id, version)
    occurred_at = DateTime.truncate(occurred_at, :microsecond)
    body = body(event_id, type, source, version, refs, occurred_at, summary, refs[:task_id])

    if byte_size(body) > @max_body,
      do: raise(ArgumentError, "outbound webhook body exceeds bound")

    sha = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
    now = now()

    %{num_rows: inserted} =
      Repo.statement!(
        "INSERT INTO outbound_webhook_events (id,type,source_kind,source_id,source_version,occurred_at,body,body_sha256,created_at) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9) ON CONFLICT (type,source_kind,source_id,source_version) DO NOTHING",
        [uuid(event_id), type, source.kind, source.id, version, occurred_at, body, sha, now]
      )

    if inserted == 0 do
      %{rows: [[retained]]} =
        Repo.statement!(
          "SELECT body_sha256 FROM outbound_webhook_events WHERE type=$1 AND source_kind=$2 AND source_id=$3 AND source_version=$4",
          [type, source.kind, source.id, version]
        )

      if retained != sha,
        do: raise(ArgumentError, "outbound webhook source key retained with different bytes")
    end

    Enum.each(targets, fn target ->
      delivery_id = Ecto.UUID.generate()

      %{num_rows: n} =
        Repo.statement!(
          "INSERT INTO outbound_webhook_deliveries (id,event_id,target_id,target_revision,state,window_started_at,next_eligible_at,created_at,updated_at) VALUES ($1,$2,$3,$4,'pending',$5,$5,$5,$5) ON CONFLICT (event_id,target_id) DO NOTHING",
          [uuid(delivery_id), uuid(event_id), target.id, target.revision, now]
        )

      if n == 1, do: enqueue(delivery_id)
    end)

    {:ok, event_id}
  end

  # Deterministic per source key so a retried capture produces identical bytes.
  def event_id(type, kind, id, version) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, Enum.join(["agentboard-webhook-v1", type, kind, id, version], <<0>>))

    Ecto.UUID.load!(<<a::48, 8::4, b::12, 2::2, c::62>>)
  end

  @doc "The shared #276 envelope projection; public references and links only."
  def body(event_id, type, source, version, refs, occurred_at, summary, task_id) do
    refs =
      refs
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)

    Jason.encode!(
      Jason.OrderedObject.new([
        {"schema_version", 1},
        {"id", event_id},
        {"type", type},
        {"occurred_at", DateTime.to_iso8601(occurred_at)},
        {"source",
         Jason.OrderedObject.new([{"kind", source.kind}, {"id", source.id}, {"version", version}])},
        {"refs", Jason.OrderedObject.new(refs)},
        {"summary", summary},
        {"links", Jason.OrderedObject.new(links(task_id))}
      ])
    )
  end

  defp links(task_id) when is_binary(task_id) do
    case Application.get_env(:agentboard, :public_board_url) do
      base when is_binary(base) and base != "" ->
        [
          {"board",
           String.trim_trailing(base, "/") <>
             "/tasks/" <> URI.encode(task_id, &URI.char_unreserved?/1)}
        ]

      _ ->
        []
    end
  end

  defp links(_), do: []

  def enqueue(delivery_id),
    do: %{"id" => delivery_id} |> Agentboard.OutboundWebhooks.Worker.new() |> Oban.insert!()

  # ---------------------------------------------------------------- dispatch

  @doc "One fenced attempt for `delivery_id`. Returns a sanitized outcome atom."
  def dispatch(delivery_id, transport \\ &Transport.post/5) do
    targets = if Config.enabled?(), do: Config.targets(), else: {:error, "disabled"}

    with {:ok, plan} <- admit(delivery_id, targets) do
      send_and_record(plan, transport)
    end
  end

  defp admit(delivery_id, targets) do
    tx(fn ->
      case lock(delivery_id) do
        nil ->
          {:done, :missing}

        row ->
          row = expire_lease(row)
          now = now()

          cond do
            row.state in ~w(delivered dead_letter parked) ->
              {:done, :terminal}

            row.state == "sending" ->
              {:done, :in_flight}

            DateTime.compare(row.next_eligible_at, now) == :gt ->
              {:done, :not_due}

            Config.paused?() or not Config.enabled?() ->
              {:done, :paused}

            DateTime.diff(now, row.window_started_at) >= @window_seconds ->
              finish(row, "dead_letter", "expired", now)
              {:done, :dead_letter}

            row.attempts_used >= @max_sends ->
              finish(row, "dead_letter", "exhausted", now)
              {:done, :dead_letter}

            true ->
              admit_target(row, targets, now)
          end
      end
    end)
  end

  defp admit_target(row, targets, now) do
    target =
      case targets do
        {:ok, list} -> Enum.find(list, &(&1.id == row.target_id))
        _ -> nil
      end

    cond do
      is_nil(target) or target.revision != row.target_revision ->
        park(row, "configuration_changed", now)
        {:done, :parked}

      true ->
        with {:ok, key} <- KeyFile.read(target.secret_file, Config.secrets_dir()),
             {:ok, address} <- Destination.admit(target.uri.host, resolver()) do
          claim(row, target, key, address, now)
        else
          {:error, :signing_unavailable} ->
            wait(row, "signing_unavailable", now, @park_retry_seconds)
            {:done, :signing_unavailable}

          {:error, "destination_unsafe"} ->
            park(row, "destination_unsafe", now)
            {:done, :parked}

          {:error, code} ->
            wait(row, code, now, @park_retry_seconds)
            {:done, :dns_failed}
        end
    end
  end

  # The claim commits before network I/O and charges one send of the budget.
  defp claim(row, target, key, address, now) do
    token = Ecto.UUID.generate()
    generation = row.claim_generation + 1
    attempts = row.attempts_used + 1

    %{rows: [[sequence]]} =
      Repo.statement!(
        "SELECT COALESCE(MAX(sequence),0)+1 FROM outbound_webhook_attempts WHERE delivery_id=$1",
        [uuid(row.id)]
      )

    Repo.statement!(
      "UPDATE outbound_webhook_deliveries SET state='sending', reason=NULL, claim_generation=$2, claim_token=$3, lease_expires_at=$4, attempts_used=$5, updated_at=$6 WHERE id=$1",
      [uuid(row.id), generation, uuid(token), DateTime.add(now, @lease_seconds), attempts, now]
    )

    attempt_id = Ecto.UUID.generate()

    Repo.statement!(
      "INSERT INTO outbound_webhook_attempts (id,delivery_id,sequence,replay_generation,claim_generation,key_id,target_revision,started_at,outcome) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,'admitted')",
      [
        uuid(attempt_id),
        uuid(row.id),
        sequence,
        row.replay_generation,
        generation,
        target.key_id,
        target.revision,
        now
      ]
    )

    {:ok,
     %{
       row: row,
       token: token,
       attempt_id: attempt_id,
       attempts: attempts,
       target: target,
       key: key,
       address: address
     }}
  end

  defp send_and_record(plan, transport) do
    timestamp = System.os_time(:second)

    signature =
      Signature.header(plan.key, plan.row.body, timestamp)

    headers = [
      {"content-type", "application/json"},
      {"user-agent", "agentboard-webhooks/1"},
      {"agentboard-signature", signature},
      {"agentboard-key-id", plan.target.key_id},
      {"agentboard-event-id", plan.row.event_id},
      {"idempotency-key", "agentboard:event:" <> plan.row.event_id}
    ]

    result = transport.(plan.target.uri, plan.address, headers, plan.row.body, 10_000)
    record(plan, classify(result))
  end

  @doc false
  def classify({:ok, status, _headers}) when status in 200..299, do: {:accepted, status, nil}
  def classify({:ok, 429, headers}), do: {:rate_limited, 429, retry_after(headers)}

  def classify({:ok, status, _}) when status == 408 or status in 500..599,
    do: {:retryable, status, nil}

  def classify({:ok, status, _}), do: {:permanent, status, nil}
  def classify({:error, _}), do: {:retryable, nil, nil}

  defp retry_after(headers) do
    case headers |> Enum.filter(fn {k, _} -> String.downcase(k) == "retry-after" end) do
      [{_, value}] ->
        case Integer.parse(String.trim(value)) do
          {seconds, ""} when seconds >= 0 -> min(seconds, 3600)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp record(plan, {outcome, status, retry_after}) do
    tx(fn ->
      row = lock(plan.row.id)
      now = now()

      Repo.statement!(
        "UPDATE outbound_webhook_attempts SET outcome=$2, http_status=$3, finished_at=$4 WHERE id=$1",
        [uuid(plan.attempt_id), Atom.to_string(outcome), status, now]
      )

      current? = row.state == "sending" and row.claim_token == plan.token

      cond do
        # A confirmed 2xx wins over exhaustion, lease expiry and newer claims.
        outcome == :accepted and row.state != "delivered" ->
          Repo.statement!(
            "UPDATE outbound_webhook_deliveries SET state='delivered', reason=NULL, delivered_at=$2, claim_token=NULL, lease_expires_at=NULL, updated_at=$2 WHERE id=$1",
            [uuid(row.id), now]
          )

          {:done, :delivered}

        outcome == :accepted ->
          {:done, :delivered}

        not current? ->
          {:done, :stale}

        outcome == :permanent ->
          finish(row, "dead_letter", "permanent", now)
          {:done, :dead_letter}

        row.attempts_used >= @max_sends ->
          finish(row, "dead_letter", "exhausted", now)
          {:done, :dead_letter}

        true ->
          delay = retry_after || backoff(row.attempts_used)
          next = DateTime.add(now, delay)

          if DateTime.diff(next, row.window_started_at) >= @window_seconds do
            finish(row, "dead_letter", "expired", now)
            {:done, :dead_letter}
          else
            Repo.statement!(
              "UPDATE outbound_webhook_attempts SET next_eligible_at=$2 WHERE id=$1",
              [uuid(plan.attempt_id), next]
            )

            Repo.statement!(
              "UPDATE outbound_webhook_deliveries SET state='retry_wait', reason=$2, claim_token=NULL, lease_expires_at=NULL, next_eligible_at=$3, updated_at=$4 WHERE id=$1",
              [uuid(row.id), Atom.to_string(outcome), next, now]
            )

            schedule(row.id, next)
            {:done, :retry_wait}
          end
      end
    end)
  end

  @doc "60s doubling to a 3600s cap plus up to 20% positive jitter."
  def backoff(attempts_used) do
    base = min(60 * Integer.pow(2, max(attempts_used - 1, 0)), 3600)
    base + :rand.uniform(div(base, 5) + 1) - 1
  end

  # An expired lease records an unknown outcome; the send already consumed budget.
  defp expire_lease(%{state: "sending", lease_expires_at: expires} = row) do
    now = now()

    if expires && DateTime.compare(expires, now) != :gt do
      Repo.statement!(
        "UPDATE outbound_webhook_attempts SET outcome='outcome_unknown', finished_at=$3 WHERE delivery_id=$1 AND claim_generation=$2 AND outcome='admitted'",
        [uuid(row.id), row.claim_generation, now]
      )

      if row.attempts_used >= @max_sends do
        finish(row, "dead_letter", "exhausted", now)
        %{row | state: "dead_letter"}
      else
        Repo.statement!(
          "UPDATE outbound_webhook_deliveries SET state='retry_wait', reason='outcome_unknown', claim_token=NULL, lease_expires_at=NULL, next_eligible_at=$2, updated_at=$2 WHERE id=$1",
          [uuid(row.id), now]
        )

        %{row | state: "retry_wait", next_eligible_at: now, claim_token: nil}
      end
    else
      row
    end
  end

  defp expire_lease(row), do: row

  defp finish(row, state, reason, now) do
    Repo.statement!(
      "UPDATE outbound_webhook_deliveries SET state=$2, reason=$3, claim_token=NULL, lease_expires_at=NULL, updated_at=$4 WHERE id=$1",
      [uuid(row.id), state, reason, now]
    )
  end

  defp park(row, reason, now), do: finish(row, "parked", reason, now)

  # Readiness gaps wait without consuming budget; the 24-hour window still applies.
  defp wait(row, reason, now, seconds) do
    next = DateTime.add(now, seconds)
    # Key failures arrive as atoms, DNS failures as strings; store text.
    reason = to_string(reason)

    Repo.statement!(
      "UPDATE outbound_webhook_deliveries SET state='retry_wait', reason=$2, next_eligible_at=$3, updated_at=$4 WHERE id=$1",
      [uuid(row.id), reason, next, now]
    )

    schedule(row.id, next)
  end

  defp schedule(id, at),
    do:
      %{"id" => id} |> Agentboard.OutboundWebhooks.Worker.new(scheduled_at: at) |> Oban.insert!()

  # ---------------------------------------------------------------- sweep

  @doc "Bounded keyset repair: re-enqueue due work and expire lost leases."
  def sweep(limit \\ 200) do
    if Config.enabled?() and not Config.paused?() do
      sweep_page(nil, limit, 0)
    else
      0
    end
  end

  defp sweep_page(after_id, limit, count) do
    now = now()

    {sql, args} =
      if after_id,
        do: {"AND id > $2", [now, uuid(after_id)]},
        else: {"", [now]}

    %{rows: rows} =
      Repo.statement!(
        "SELECT id FROM outbound_webhook_deliveries WHERE ((state IN ('pending','retry_wait') AND next_eligible_at <= $1) OR (state='sending' AND lease_expires_at <= $1)) #{sql} ORDER BY id LIMIT 100",
        args
      )

    ids = Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)

    Enum.each(ids, fn id ->
      tx(fn ->
        case lock(id) do
          nil -> {:done, :missing}
          row -> expire_lease(row) && {:done, :ok}
        end
      end)

      enqueue(id)
    end)

    count = count + length(ids)

    if length(ids) == 100 and count < limit,
      do: sweep_page(List.last(ids), limit, count),
      else: count
  end

  # ---------------------------------------------------------------- captain reads/replay

  @doc "Captain-only, non-consuming page of sanitized delivery rows."
  def deliveries(params) do
    with {:ok, limit} <- page_limit(params["limit"]),
         {:ok, state} <- state_filter(params["state"]),
         {:ok, cursor} <- cursor(params["cursor"]) do
      {where, args} =
        [
          if(state, do: {"d.state = $?", state}),
          if(is_binary(params["target"]), do: {"d.target_id = $?", params["target"]}),
          if(cursor, do: {"(d.created_at, d.id) > ($?, $?)", cursor})
        ]
        |> Enum.reject(&is_nil/1)
        |> number()

      %{rows: rows} =
        Repo.statement!(
          "SELECT d.id, d.event_id, e.type, e.source_kind, e.source_id, d.target_id, d.target_revision, d.state, d.reason, d.attempts_used, d.replay_generation, d.window_started_at, d.next_eligible_at, d.delivered_at, d.created_at, d.updated_at FROM outbound_webhook_deliveries d JOIN outbound_webhook_events e ON e.id=d.event_id #{where} ORDER BY d.created_at, d.id LIMIT #{limit + 1}",
          args
        )

      items = rows |> Enum.take(limit) |> Enum.map(&delivery_json/1)

      next =
        if length(rows) > limit do
          last = List.last(items)
          Base.url_encode64(Jason.encode!([last["created_at"], last["id"]]), padding: false)
        end

      {:ok, %{"deliveries" => items, "next_cursor" => next, "summary" => summary()}}
    end
  end

  defp number(clauses) do
    {parts, args, _} =
      Enum.reduce(clauses, {[], [], 1}, fn
        {sql, [a, b]}, {parts, args, n} ->
          sql =
            sql
            |> String.replace("$?", "$#{n}", global: false)
            |> String.replace("$?", "$#{n + 1}", global: false)

          {parts ++ [sql], args ++ [a, b], n + 2}

        {sql, value}, {parts, args, n} ->
          {parts ++ [String.replace(sql, "$?", "$#{n}")], args ++ [value], n + 1}
      end)

    {if(parts == [], do: "", else: "WHERE " <> Enum.join(parts, " AND ")), args}
  end

  defp summary do
    %{rows: rows} =
      Repo.statement!(
        "SELECT target_id, state, count(*), min(next_eligible_at) FILTER (WHERE state IN ('pending','retry_wait')) FROM outbound_webhook_deliveries GROUP BY target_id, state ORDER BY target_id, state",
        []
      )

    now = now()

    Enum.map(rows, fn [target, state, count, oldest] ->
      %{
        "target" => target,
        "state" => state,
        "count" => count,
        "oldest_due_seconds" => if(oldest, do: max(DateTime.diff(now, oldest), 0))
      }
    end)
  end

  def attempts(delivery_id) do
    with {:ok, _} <- Ecto.UUID.cast(delivery_id) do
      %{rows: rows} =
        Repo.statement!(
          "SELECT sequence, replay_generation, claim_generation, key_id, target_revision, started_at, finished_at, outcome, http_status, next_eligible_at FROM outbound_webhook_attempts WHERE delivery_id=$1 ORDER BY sequence",
          [uuid(delivery_id)]
        )

      keys =
        ~w(sequence replay_generation claim_generation key_id target_revision started_at finished_at outcome http_status next_eligible_at)

      {:ok,
       %{
         "delivery_id" => delivery_id,
         "attempts" => Enum.map(rows, &(Enum.zip(keys, &1) |> Map.new()))
       }}
    else
      _ -> {:error, "invalid_input", "Unknown delivery ID"}
    end
  end

  @doc "Exact-ID captain replay of dead-letter/parked deliveries; event bytes and identity are preserved."
  def replay(actor_id, %{"ids" => ids, "reason" => reason})
      when is_list(ids) and length(ids) in 1..20 and is_binary(reason) do
    cond do
      String.trim(reason) == "" or String.length(reason) > 500 ->
        {:error, "invalid_input", "A bounded replay reason is required"}

      not Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))) ->
        {:error, "invalid_input", "Replay names exact delivery IDs"}

      true ->
        targets = Config.targets()

        tx(fn ->
          results = Enum.map(Enum.uniq(ids), &replay_one(&1, actor_id, reason, targets))

          if Enum.all?(results, &match?({:ok, _}, &1)),
            do: {:done, {:ok, %{"replayed" => Enum.map(results, &elem(&1, 1))}}},
            else: Repo.rollback(Enum.find(results, &match?({:error, _, _}, &1)))
        end)
        |> case do
          {:error, code, message} -> {:error, code, message}
          other -> other
        end
    end
  end

  def replay(_, _), do: {:error, "invalid_input", "Replay requires 1-20 exact ids and a reason"}

  defp replay_one(id, actor_id, reason, targets) do
    with row when not is_nil(row) <- lock(id),
         true <-
           row.state in ~w(dead_letter parked) ||
             {:error, "conflict", "Only dead-letter or parked deliveries can be replayed"},
         {:ok, list} <-
           (case targets do
              {:ok, list} -> {:ok, list}
              _ -> {:error, "conflict", "Outbound webhook configuration is not ready"}
            end),
         %{} = target <-
           Enum.find(list, &(&1.id == row.target_id)) ||
             {:error, "conflict", "Target is no longer configured"} do
      now = now()
      generation = row.replay_generation + 1

      Repo.statement!(
        "INSERT INTO outbound_webhook_replays (id,delivery_id,actor_id,reason,prior_state,target_revision,replay_generation,created_at) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
        [
          uuid(Ecto.UUID.generate()),
          uuid(id),
          actor_id,
          reason,
          row.state,
          target.revision,
          generation,
          now
        ]
      )

      Repo.statement!(
        "UPDATE outbound_webhook_deliveries SET state='pending', reason=NULL, target_revision=$2, replay_generation=$3, attempts_used=0, window_started_at=$4, next_eligible_at=$4, claim_token=NULL, lease_expires_at=NULL, updated_at=$4 WHERE id=$1",
        [uuid(id), target.revision, generation, now]
      )

      enqueue(id)

      {:ok,
       %{"id" => id, "replay_generation" => generation, "target_revision" => target.revision}}
    else
      nil -> {:error, "not_found", "Delivery not found"}
      {:error, _, _} = error -> error
    end
  end

  # ---------------------------------------------------------------- helpers

  defp lock(id) do
    %{rows: rows} =
      Repo.statement!(
        "SELECT d.id, d.event_id, d.target_id, d.target_revision, d.state, d.claim_generation, d.claim_token, d.lease_expires_at, d.replay_generation, d.attempts_used, d.window_started_at, d.next_eligible_at, e.body FROM outbound_webhook_deliveries d JOIN outbound_webhook_events e ON e.id=d.event_id WHERE d.id=$1 FOR UPDATE OF d",
        [uuid(id)]
      )

    case rows do
      [
        [
          id,
          event_id,
          target_id,
          revision,
          state,
          generation,
          token,
          lease,
          replay,
          attempts,
          window,
          next,
          body
        ]
      ] ->
        %{
          id: Ecto.UUID.load!(id),
          event_id: Ecto.UUID.load!(event_id),
          target_id: target_id,
          target_revision: revision,
          state: state,
          claim_generation: generation,
          claim_token: token && Ecto.UUID.load!(token),
          lease_expires_at: lease,
          replay_generation: replay,
          attempts_used: attempts,
          window_started_at: window,
          next_eligible_at: next,
          body: body
        }

      [] ->
        nil
    end
  end

  defp delivery_json(row) do
    keys =
      ~w(id event_id type source_kind source_id target_id target_revision state reason attempts_used replay_generation window_started_at next_eligible_at delivered_at created_at updated_at)

    keys
    |> Enum.zip(row)
    |> Map.new(fn
      {k, v} when k in ~w(id event_id) -> {k, Ecto.UUID.load!(v)}
      {k, %DateTime{} = v} -> {k, DateTime.to_iso8601(v)}
      pair -> pair
    end)
  end

  defp page_limit(nil), do: {:ok, 50}
  defp page_limit(value) when is_integer(value) and value in 1..@page_max, do: {:ok, value}

  defp page_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 1..@page_max -> {:ok, n}
      _ -> {:error, "invalid_input", "limit must be 1-#{@page_max}"}
    end
  end

  defp page_limit(_), do: {:error, "invalid_input", "limit must be 1-#{@page_max}"}

  defp state_filter(nil), do: {:ok, nil}

  defp state_filter(state)
       when state in ~w(pending sending retry_wait parked delivered dead_letter),
       do: {:ok, state}

  defp state_filter(_), do: {:error, "invalid_input", "Unknown delivery state"}

  defp cursor(nil), do: {:ok, nil}

  defp cursor(value) when is_binary(value) do
    with {:ok, raw} <- Base.url_decode64(value, padding: false),
         {:ok, [at, id]} <- Jason.decode(raw),
         {:ok, at, _} <- DateTime.from_iso8601(at),
         {:ok, _} <- Ecto.UUID.cast(id) do
      {:ok, [at, uuid(id)]}
    else
      _ -> {:error, "invalid_input", "Invalid cursor"}
    end
  end

  defp cursor(_), do: {:error, "invalid_input", "Invalid cursor"}

  defp resolver,
    do: Application.get_env(:agentboard, :outbound_webhook_resolver, &Destination.resolve/1)

  defp tx(fun) do
    case Repo.transaction(fun) do
      {:ok, {:done, :missing}} -> {:error, :missing}
      {:ok, {:done, {:ok, _} = ok}} -> ok
      {:ok, {:done, outcome}} -> outcome
      {:ok, {:ok, _} = ok} -> ok
      {:error, {:error, code, message}} -> {:error, code, message}
      {:error, reason} -> {:error, reason}
    end
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
