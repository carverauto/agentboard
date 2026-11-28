defmodule Agentboard.Application do
  use Application

  @impl true
  def start(_type, _args) do
    # Repo owns a connection pool; contexts run in each request/LiveView process.
    # PubSub owns subscriptions, and Endpoint owns network connections.
    Agentboard.MessageMode.report_activation()

    children = [
      Agentboard.Repo,
      Agentboard.Vault,
      {Phoenix.PubSub, name: Agentboard.PubSub},
      Agentboard.FrontendAuth.Sessions,
      Agentboard.RateLimits.Owner,
      Agentboard.Notifications,
      {Oban,
       worker_config(
         repo: Agentboard.Repo,
         queues: [
           housekeeping: 1,
           decision_policy: [limit: 2],
           cooperation: [
             limit: 2,
             paused: not Application.get_env(:agentboard, :cooperation_enabled, false)
           ],
           delivery_discovery: [limit: 1, paused: not discovery_enabled?()],
           delivery_scheduler: [limit: 1, paused: not observation_enabled?()],
           delivery_polling: [limit: 4, paused: not observation_enabled?()],
           mattermost_router: [limit: 1, paused: not bridge_enabled?()],
           mattermost_sender: [limit: 2, paused: not bridge_enabled?()],
           mattermost_provision: [limit: 1],
           fleet_refill: [limit: 1, paused: not refill_enabled?()],
           intake: [limit: 2, paused: not intake_enabled?()],
           seat_supply: [limit: 1, paused: not supply_enabled?()],
           outbound_webhooks: [limit: 2, paused: not webhooks_enabled?()]
         ],
         plugins: [Oban.Plugins.Cron, Oban.Plugins.Pruner]
       )},
      {Task.Supervisor, name: Agentboard.Mattermost.InboundTasks},
      Agentboard.Mattermost.InboundStream,
      AgentboardWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Agentboard.Supervisor)
  end

  defp discovery_enabled?, do: Application.get_env(:agentboard, :pr_discovery_enabled, false)

  defp observation_enabled?, do: Agentboard.Delivery.Scheduling.enabled?()

  defp bridge_enabled?, do: Agentboard.Mattermost.Bridge.enabled?()

  defp refill_enabled?, do: Agentboard.FleetRefill.enabled?()

  defp intake_enabled?, do: Agentboard.Intake.enabled?()

  defp supply_enabled?, do: Agentboard.SeatSupply.enabled?()

  defp webhooks_enabled?, do: Agentboard.OutboundWebhooks.Config.enabled?()

  defp worker_config(options) do
    config =
      AshOban.config(
        [
          Agentboard.Housekeeping,
          Agentboard.Board,
          Agentboard.Delivery,
          Agentboard.Cooperation,
          Agentboard.Mattermost,
          Agentboard.Intake
        ],
        options
      )

    plugins =
      Enum.map(config[:plugins], fn
        {Oban.Plugins.Cron, opts} ->
          entries =
            Enum.reject(opts[:crontab] || [], fn
              {_, Agentboard.DecisionPolicy.ApplyCreated, _} -> true
              {_, Agentboard.Delivery.ReconcileLinks, _} -> not discovery_enabled?()
              {_, Agentboard.Delivery.ScheduleDue, _} -> not observation_enabled?()
              {_, Agentboard.Delivery.ScheduleBases, _} -> not observation_enabled?()
              {_, Agentboard.Delivery.RecoverWorkflows, _} -> not observation_enabled?()
              {_, Agentboard.Delivery.ReconcileMergedReviews, _} -> not observation_enabled?()
              {_, Agentboard.Delivery.ReconcileDuplicates, _} -> not observation_enabled?()
              {_, Agentboard.Mattermost.RoutePending, _} -> not bridge_enabled?()
              {_, Agentboard.FleetRefill.RefillFleets, _} -> not refill_enabled?()
              {_, Agentboard.Intake.DispatchDue, _} -> not intake_enabled?()
              {_, Agentboard.SeatSupply.SupplyFleets, _} -> not supply_enabled?()
              _ -> false
            end)

          entries =
            if webhooks_enabled?(),
              do: entries ++ [{"* * * * *", Agentboard.OutboundWebhooks.Sweep}],
              else: entries

          {Oban.Plugins.Cron, Keyword.put(opts, :crontab, entries)}

        plugin ->
          plugin
      end)

    Keyword.put(config, :plugins, plugins)
  end

  @impl true
  def config_change(changed, _new, removed) do
    AgentboardWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
