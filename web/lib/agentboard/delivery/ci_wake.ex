defmodule Agentboard.Delivery.CiWake do
  @moduledoc """
  Wakes the seat that owns a PR when GitHub reports a failed check on it.

  Event-driven only: everything comes from the signed hook payload, with no
  GitHub API read. The PR maps to a seat through its `seat:<agent-id>` label
  (recorded from `pull_request` events), then through the board task whose PR
  link names it. One wake per PR head, shared with the PR poll's first
  failure notice (`claim/4`): the hook is the fast path, the poll is the
  backstop for missed deliveries, and neither repeats the other. Later failures
  on the same head are not re-sent, so the seat should inspect every check. The wake is an
  ordinary board message, which records the `unread_dm` wake intent that
  `agentboard wait` and host delivery already consume.
  """
  alias Agentboard.Board.Operations, as: Ops
  alias Agentboard.Board.Resources.Agent
  alias Agentboard.Repo

  @actor %{"agent" => "ci-accountability", "model" => "system", "harness" => "ash"}
  @failures ~w(failure timed_out startup_failure)
  @label ~r/\Aseat:([a-z][a-z0-9_-]{0,31})\z/
  @sha ~r/\A[0-9a-f]{40}\z/
  @max_prs 5

  @doc "True when the delivery ID was already handled."
  def seen?(nil), do: false

  def seen?(delivery) do
    match?(
      %{rows: [_]},
      Repo.statement!("SELECT 1 FROM github_hook_deliveries WHERE id=$1", [delivery])
    )
  end

  @doc "Records a handled delivery and prunes entries older than GitHub's redelivery window."
  def remember(nil, _event), do: :ok

  def remember(delivery, event) do
    Repo.statement!(
      "INSERT INTO github_hook_deliveries(id,event,received_at) VALUES ($1,$2,clock_timestamp()) ON CONFLICT DO NOTHING",
      [delivery, event]
    )

    Repo.statement!(
      "DELETE FROM github_hook_deliveries WHERE received_at < clock_timestamp() - interval '7 days'",
      []
    )

    :ok
  end

  @doc "Records the PR's seat label from a pull_request event."
  def record_labels(repository, %{"number" => number, "labels" => labels})
      when is_integer(number) and number > 0 and is_list(labels) do
    seats =
      for %{"name" => name} when is_binary(name) <- labels,
          [_, seat] <- [Regex.run(@label, name)],
          uniq: true,
          do: seat

    # Zero or several seat labels leave the PR to the task-link fallback.
    seat =
      case seats do
        [only] -> only
        _ -> nil
      end

    Repo.statement!(
      "INSERT INTO github_pr_seats(repository,number,seat_id,updated_at) VALUES ($1,$2,$3,clock_timestamp()) " <>
        "ON CONFLICT (repository,number) DO UPDATE SET seat_id=EXCLUDED.seat_id, updated_at=EXCLUDED.updated_at",
      [String.downcase(repository), number, seat]
    )

    {:ok, %{status: "recorded", seat: seat}}
  end

  def record_labels(_repository, _pr), do: {:ok, %{status: "ignored"}}

  @doc """
  Normalizes a completed workflow_run, check_suite or check_run payload into
  a failure, or nil when it is not a failed check on a same-repository PR.
  """
  def failure(event, payload) do
    with %{"action" => "completed", "repository" => %{"full_name" => repository} = repo} <-
           payload,
         {:ok, source} <- source(event, payload),
         true <- source["conclusion"] in @failures,
         sha when is_binary(sha) <- source["head_sha"],
         true <- Regex.match?(@sha, sha),
         [_ | _] = numbers <- pr_numbers(source["pull_requests"], repo["id"]) do
      %{
        repository: repository,
        numbers: Enum.take(numbers, @max_prs),
        head_sha: sha,
        check: text(source["name"] || get_in(source, ["app", "name"]) || event),
        conclusion: source["conclusion"],
        url: https(source["details_url"]) || https(source["html_url"])
      }
    else
      _ -> nil
    end
  end

  defp source("workflow_run", %{"workflow_run" => run}) when is_map(run), do: {:ok, run}
  defp source("check_suite", %{"check_suite" => suite}) when is_map(suite), do: {:ok, suite}

  defp source("check_run", %{"check_run" => run}) when is_map(run) do
    prs = run["pull_requests"] || get_in(run, ["check_suite", "pull_requests"])
    {:ok, Map.put(run, "pull_requests", prs)}
  end

  defp source(_, _), do: :error

  # Fork PRs and PRs into another repository are not seat work here.
  defp pr_numbers(prs, repo_id) when is_list(prs) do
    for %{"number" => n} = pr when is_integer(n) and n > 0 <- prs,
        get_in(pr, ["base", "repo", "id"]) in [nil, repo_id],
        uniq: true,
        do: n
  end

  defp pr_numbers(_, _), do: []

  @doc "Sends at most one wake per PR head. Returns the per-PR outcomes."
  def wake(%{numbers: numbers} = failure) do
    if Application.get_env(:agentboard, :cooperation_enabled, false) do
      Enum.reduce_while(numbers, {:ok, []}, fn number, {:ok, acc} ->
        case wake_pr(failure, number) do
          {:ok, outcome} -> {:cont, {:ok, [outcome | acc]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, outcomes} -> {:ok, Enum.reverse(outcomes)}
        error -> error
      end
    else
      {:ok, [%{status: "cooperation_disabled"}]}
    end
  end

  defp wake_pr(failure, number) do
    pr_url = "https://github.com/#{failure.repository}/pull/#{number}"

    case route(failure.repository, number, pr_url) do
      nil ->
        {:ok, %{pr: pr_url, status: "unrouted"}}

      {recipient, task} ->
        note = %{"to" => recipient, "body" => body(failure, pr_url)}
        note = if task, do: Map.put(note, "task", task), else: note

        # A task order needs an active, admitted recipient. A parked or
        # unscoped seat still gets the same wake as a plain note.
        sent =
          case task && send(failure, number, Map.put(note, "kind", "task_order")) do
            {:ok, _} = ok -> ok
            _ -> send(failure, number, note)
          end

        case sent do
          {:ok, nil} ->
            {:ok, %{pr: pr_url, status: "duplicate"}}

          {:ok, message} ->
            {:ok, %{pr: pr_url, status: "woken", to: recipient, message_id: message.id}}

          error ->
            error
        end
    end
  end

  defp send(failure, number, data) do
    Ops.transaction(fn ->
      if claim(failure.repository, number, failure.head_sha, data["to"]) do
        message = Ops.send_message(@actor, data, Ops.now())

        Repo.statement!(
          "UPDATE github_ci_wakes SET message_id=$4 WHERE repository=$1 AND number=$2 AND head_sha=$3",
          [String.downcase(failure.repository), number, failure.head_sha, message.id]
        )

        message
      end
    end)
  end

  @doc """
  Claims the single first CI-failure notice for a PR head, shared by this hook
  and the PR poll (Accountability). True only for the first claimant; call it
  inside the transaction that sends the notice.
  """
  def claim(repository, number, head_sha, recipient) when is_binary(number) do
    case Integer.parse(number) do
      {n, ""} when n > 0 and n < 9_223_372_036_854_775_807 ->
        claim(repository, n, head_sha, recipient)

      _ ->
        true
    end
  end

  def claim(repository, number, head_sha, recipient) do
    %{num_rows: rows} =
      Repo.statement!(
        "INSERT INTO github_ci_wakes(repository,number,head_sha,recipient_id,created_at) " <>
          "VALUES ($1,$2,$3,$4,clock_timestamp()) ON CONFLICT DO NOTHING RETURNING 1",
        [String.downcase(repository), number, head_sha, recipient]
      )

    rows == 1
  end

  # Label first, then the open board task linked to this PR.
  defp route(repository, number, pr_url) do
    labelled =
      case Repo.statement!(
             "SELECT seat_id FROM github_pr_seats WHERE repository=$1 AND number=$2 AND seat_id IS NOT NULL",
             [String.downcase(repository), number]
           ) do
        %{rows: [[seat]]} -> seat
        _ -> nil
      end

    task =
      case Repo.statement!(
             "SELECT id, assignee_id FROM tasks WHERE lower(pr_url)=lower($1) AND status NOT IN ('done','cancelled') " <>
               "ORDER BY updated_at DESC LIMIT 1",
             [pr_url]
           ) do
        %{rows: [[id, assignee]]} -> {id, assignee}
        _ -> nil
      end

    recipient = labelled || (task && elem(task, 1))

    if is_binary(recipient) && Ash.get!(Agent, recipient, not_found_error?: false) do
      task_id = if task && elem(task, 1) == recipient, do: elem(task, 0)
      {recipient, task_id}
    end
  end

  defp body(failure, pr_url) do
    "CI failed on your PR #{pr_url} at #{String.slice(failure.head_sha, 0, 12)}: " <>
      "#{failure.check} (#{failure.conclusion})." <>
      if(failure.url, do: " Run: #{failure.url}.", else: "") <>
      " Inspect every failing check (later failures on this head are not re-sent), " <>
      "fix and push, or record a blocker."
  end

  defp text(value) when is_binary(value),
    do: value |> String.replace(~r/[\x00-\x1f\x7f]+/, " ") |> String.slice(0, 200)

  defp text(_), do: "check"

  defp https("https://" <> _ = url) when byte_size(url) <= 500,
    do: if(String.match?(url, ~r/\A[[:graph:]]+\z/), do: url)

  defp https(_), do: nil
end
