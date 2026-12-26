defmodule AgentboardWeb.WorkflowHookController do
  @moduledoc """
  Signature-verified GitHub hook intake, separate from agent/captain/worker
  credentials. workflow_run cues default-branch accountability; failed
  workflow_run, check_suite and check_run events on a PR wake its seat;
  pull_request events record the PR's seat label.
  """
  use Phoenix.Controller, formats: [:json]
  alias Agentboard.Delivery.{CiWake, WorkflowMonitor}

  @events ~w(workflow_run check_suite check_run pull_request ping)
  @label_actions ~w(opened reopened labeled unlabeled synchronize)

  def create(conn, _) do
    secret = secret()

    cond do
      !Agentboard.Delivery.Scheduling.enabled?() -> reply(conn, 503, "disabled")
      !is_binary(secret) or byte_size(secret) < 32 -> reply(conn, 503, "unconfigured")
      event(conn) not in @events -> reply(conn, 400, "unsupported_event")
      true -> verify(conn, secret)
    end
  end

  defp event(conn) do
    case get_req_header(conn, "x-github-event") do
      [event] -> event
      _ -> nil
    end
  end

  defp verify(conn, secret) do
    case read_body(conn, length: 1_048_576, read_length: 1_048_576, read_timeout: 5000) do
      {:ok, body, conn} ->
        expected =
          "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, body), case: :lower)

        with [signature] <- get_req_header(conn, "x-hub-signature-256"),
             true <-
               byte_size(signature) == byte_size(expected) and
                 Plug.Crypto.secure_compare(signature, expected),
             {:ok, payload} <- Jason.decode(body) do
          if event(conn) == "ping", do: reply(conn, 200, "pong"), else: dispatch(conn, payload)
        else
          _ -> reply(conn, 401, "invalid_signature_or_body")
        end

      {:more, _, conn} ->
        reply(conn, 413, "too_large")

      {:error, _} ->
        reply(conn, 400, "invalid_body")
    end
  end

  # X-GitHub-Delivery is recorded only after the event was handled, so a
  # failed attempt stays redeliverable.
  defp dispatch(conn, payload) do
    delivery = delivery(conn)
    event = event(conn)

    with false <- CiWake.seen?(delivery),
         {:ok, repository} <- watched(payload),
         {:ok, code, result} <- handle(event, repository, payload) do
      CiWake.remember(delivery, event)
      conn |> put_status(code) |> json(result)
    else
      true -> reply(conn, 200, "duplicate")
      {:error, code, status} -> reply(conn, code, status)
    end
  end

  defp delivery(conn) do
    case get_req_header(conn, "x-github-delivery") do
      [id] when byte_size(id) in 1..100 -> if String.match?(id, ~r/\A[[:graph:]]+\z/), do: id
      _ -> nil
    end
  end

  defp watched(%{"repository" => %{"full_name" => repository}}) when is_binary(repository) do
    repos = Application.get_env(:agentboard, :workflow_repositories, [])

    if repository in repos && Regex.match?(~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/, repository),
      do: {:ok, repository},
      else: {:error, 403, "repository_not_watched"}
  end

  defp watched(_), do: {:error, 400, "invalid_completed_run"}

  defp handle(
         "workflow_run",
         repository,
         %{
           "action" => "completed",
           "workflow_run" => %{"id" => run_id}
         } = payload
       )
       when is_integer(run_id) and run_id > 0 do
    with {:ok, queued} <- queue_default_branch(repository, run_id, payload),
         {:ok, wakes} <- wake("workflow_run", payload) do
      {:ok, 202, Map.put(queued, :wakes, wakes)}
    end
  end

  defp handle("workflow_run", _, _), do: {:error, 400, "invalid_completed_run"}

  defp handle(event, _repository, payload) when event in ~w(check_suite check_run) do
    case wake(event, payload) do
      {:ok, []} -> {:ok, 200, %{status: "ignored"}}
      {:ok, wakes} -> {:ok, 202, %{status: "processed", wakes: wakes}}
      error -> error
    end
  end

  defp handle("pull_request", repository, %{"action" => action, "pull_request" => pr})
       when action in @label_actions and is_map(pr) do
    {:ok, result} = CiWake.record_labels(repository, pr)
    {:ok, 200, result}
  end

  defp handle("pull_request", _, _), do: {:ok, 200, %{status: "ignored"}}

  # The default-branch collector reads GitHub before deciding a run is off the
  # default branch. When the signed payload already says so (a PR event or a
  # head branch other than the default), skip the cue so PR CI costs no API
  # budget; the collector still verifies every run it does take.
  defp queue_default_branch(_repository, _run_id, %{"workflow_run" => %{"event" => event}})
       when event in ~w(pull_request pull_request_target),
       do: {:ok, %{queued: false, reason: "not_default_branch"}}

  defp queue_default_branch(_repository, _run_id, %{
         "workflow_run" => %{"head_branch" => branch},
         "repository" => %{"default_branch" => default}
       })
       when is_binary(branch) and is_binary(default) and branch != default,
       do: {:ok, %{queued: false, reason: "not_default_branch"}}

  defp queue_default_branch(repository, run_id, _payload), do: queue(repository, run_id)

  defp queue(repository, run_id) do
    case WorkflowMonitor.queue(repository, Integer.to_string(run_id)) do
      {:ok, queued} -> {:ok, queued}
      {:error, _, _} -> {:error, 503, "unavailable"}
    end
  end

  defp wake(event, payload) do
    case CiWake.failure(event, payload) do
      nil ->
        {:ok, []}

      failure ->
        case CiWake.wake(failure) do
          {:ok, wakes} -> {:ok, wakes}
          {:error, _, _} -> {:error, 503, "unavailable"}
        end
    end
  end

  defp secret do
    case Application.get_env(:agentboard, :workflow_webhook_secret_file) do
      path when is_binary(path) ->
        case File.read(path) do
          {:ok, value} -> String.trim_trailing(value, "\n")
          {:error, _} -> nil
        end

      _ ->
        nil
    end
  end

  defp reply(conn, code, status), do: conn |> put_status(code) |> json(%{status: status})
end
