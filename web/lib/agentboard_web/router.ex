defmodule AgentboardWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(Plug.Parsers, parsers: [:urlencoded], pass: ["*/*"], length: 16_384)
    plug(:fetch_session)
    plug(AgentboardWeb.Plugs.FrontendAuth)
    plug(:put_root_layout, html: {AgentboardWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  scope "/", AgentboardWeb do
    pipe_through(:browser)

    live_session :authenticated, on_mount: [{AgentboardWeb.FrontendAuthLive, :default}] do
      live("/", BoardLive, :board)
      live("/tasks/:id", BoardLive, :task)
      live("/prs", PRLive, :index)
      live("/prs/:id", PRLive, :detail)
      live("/agents", BoardLive, :agents)
      live("/messages", BoardLive, :messages)
      live("/quota", BoardLive, :quota)
      live("/context", ContextLive, :index)
      live("/context/:id", ContextLive, :entry)
      live("/archive", BoardLive, :archive)
      live("/settings", SettingsLive)
    end
  end

  pipeline :captain_control do
    plug(AgentboardWeb.Plugs.RateLimit)
  end

  scope "/auth", AgentboardWeb do
    pipe_through(:browser)
    post("/logout", FrontendAuthController, :logout)
    get("/reauthenticate", FrontendAuthController, :reauthenticate)
  end

  scope "/settings", AgentboardWeb do
    pipe_through([:browser, :captain_control])
    post("/unlock", CaptainController, :unlock)
    post("/lock", CaptainController, :lock)
    post("/agent-tokens/:action", AgentTokenController, :browser_mutate)
  end

  pipeline :api do
    plug(AgentboardWeb.Plugs.RateLimit)
    plug(:accepts, ["json"])
    plug(AgentboardWeb.Plugs.JSONBody)
  end

  pipeline :watch_api do
    plug(AgentboardWeb.Plugs.RateLimit)
    plug(AgentboardWeb.Plugs.JSONBody)
  end

  pipeline :documents do
    plug(AgentboardWeb.Plugs.RateLimit)
    plug(:fetch_session)
    plug(AgentboardWeb.Plugs.FrontendAuth)
  end

  scope "/documents", AgentboardWeb do
    pipe_through(:documents)
    get("/:id", DocumentController, :show)
    get("/:id/html", DocumentController, :content)
    get("/:id/download", DocumentController, :download)
  end

  # Read-only board message history download (NDJSON) behind frontend auth.
  scope "/messages", AgentboardWeb do
    pipe_through(:documents)
    get("/export", MessageExportController, :download)
  end

  pipeline :compatible do
    plug(AgentboardWeb.Plugs.Compatibility)
    plug(AgentboardWeb.Plugs.AgentAuth)
  end

  pipeline :github_hook do
    plug(AgentboardWeb.Plugs.RateLimit)
    plug(:accepts, ["json"])
  end

  scope "/api/v1/hooks", AgentboardWeb do
    pipe_through([:github_hook, :compatible])
    post("/github", WorkflowHookController, :create)
  end

  # Mattermost posts slash commands as forms and authenticates with the
  # command's own token; the controller verifies it in every auth mode.
  pipeline :slash_hook do
    plug(AgentboardWeb.Plugs.RateLimit)
  end

  scope "/api/v1/hooks", AgentboardWeb do
    pipe_through([:slash_hook, :compatible])
    post("/mattermost/board", BoardSlashController, :create)
  end

  scope "/health", AgentboardWeb do
    get("/live", HealthController, :live)
    get("/ready", HealthController, :ready)
  end

  scope "/api/v1", AgentboardWeb do
    pipe_through(:api)
    get("/meta", MetaController, :show)
  end

  scope "/api/v1", AgentboardWeb do
    pipe_through([:watch_api, :compatible])
    get("/tasks/watch", WatchController, :tasks)
    get("/messages/watch", WatchController, :messages)
    get("/quota/watch", WatchController, :quota)
  end

  scope "/api/v1", AgentboardWeb do
    pipe_through([:api, :compatible])
    get("/coordinator/tick", CoordinatorController, :tick)
    get("/coordinator/decisions/:id", CoordinatorController, :show)
    post("/coordinator/ack", CoordinatorController, :ack)
    post("/coordinator/heartbeat", CoordinatorController, :heartbeat)
    post("/workers/provision", WorkerController, :provision)
    post("/workers/:worker_id/resolve_attempt", WorkerController, :resolve_attempt)
    post("/obligations/:id/responsibility", WorkerController, :responsibility)
    post("/workers/:worker_id/revoke", WorkerController, :revoke)
    post("/workers/:worker_id/native-approval", WorkerController, :native_approval)
    post("/workers/:worker_id/native-retire", WorkerController, :native_retire)

    get(
      "/hosts/:host_id/workers/:worker_id/native-authority",
      WorkerController,
      :native_authority
    )

    get("/workers/:worker_id/:operation", WorkerController, :operate)
    post("/workers/:worker_id/attempts/:attempt_id/:operation", WorkerController, :operate)
    post("/workers/:worker_id/:operation", WorkerController, :operate)
    get("/hosts/:host_id/wake-intents/:worker_id", WorkerController, :wake)
    post("/hosts/:host_id/wake-intents/:worker_id/:operation", WorkerController, :wake)
    get("/decisions/policy", DecisionPolicyController, :index)
    get("/decisions/policy/versions/:id", DecisionPolicyController, :show)
    post("/decisions/policy/validate", DecisionPolicyController, :validate)
    post("/decisions/policy/plan", DecisionPolicyController, :plan)
    post("/decisions/policy/explain/:id", DecisionPolicyController, :explain)
    get("/decisions/policy/ledger", DecisionPolicyController, :ledger)
    post("/decisions/policy/drafts", DecisionPolicyController, :draft)
    post("/decisions/policy/versions/:id/approve", DecisionPolicyController, :approve)
    post("/decisions/policy/versions/:id/activate", DecisionPolicyController, :activate)
    post("/decisions/policy/deactivate", DecisionPolicyController, :deactivate)
    post("/decisions/policy/apply/:id", DecisionPolicyController, :apply)
    get("/decisions/wakes", DecisionController, :wakes)
    post("/decisions/wakes/:id/:action", DecisionController, :wake_mutate)
    get("/decisions/waiting", DecisionController, :waiting)
    post("/decisions/promote", DecisionController, :promote)
    get("/decisions", DecisionController, :index)
    post("/decisions", DecisionController, :create)
    get("/decisions/:id/conversation", DecisionConversationController, :show)
    post("/decisions/:id/conversation", DecisionConversationController, :notify)
    post("/decisions/:id/conversation/replies", DecisionConversationController, :reply)
    post("/decisions/:id/conversation/reconcile", DecisionConversationController, :reconcile)
    get("/decisions/:id", DecisionController, :show)
    post("/decisions/:id/:action", DecisionController, :mutate)
    get("/prs", APIController, :prs)
    post("/publications/bind", APIController, :bind_publication)
    post("/conflicts/resolve-source", APIController, :resolve_conflict_source)
    get("/prs/:id", APIController, :pr)
    post("/prs/:id/duplicate-decision", APIController, :duplicate_decision)
    get("/quota", APIController, :quota)
    post("/quota", APIController, :push_quota)
    get("/context/search", APIController, :context_search)
    get("/context/feed", APIController, :context_feed)
    get("/context/:id", APIController, :context_show)
    post("/context", APIController, :context_publish)
    post("/context/:id/ack", APIController, :context_ack)
    post("/intake", IntakeController, :create)
    post("/intake/import", IntakeController, :import_issues)
    get("/intake/:id", IntakeController, :show)
    post("/intake/:id/cancel", IntakeController, :cancel)
    post("/intake/:id/items/:item_id/:action", IntakeController, :resolve)
    get("/fleet/status", FleetStatusController, :show)
    get("/fleets/:id/loadout", FleetLoadoutController, :show)
    put("/fleets/:id/loadout", FleetLoadoutController, :replace)
    post("/fleets/:id/activate", FleetLoadoutController, :activate)
    post("/fleets/:id/deactivate", FleetLoadoutController, :deactivate)
    get("/fleets/:id/refill", FleetLoadoutController, :refill)
    get("/fleets/:id/supply", FleetLoadoutController, :supply)
    post("/fleets/:id/launch-intents/:intent_id/abandon", FleetLoadoutController, :abandon)
    put("/fleet-hosts/:host_id", FleetLoadoutController, :enroll_host)
    get("/fleet-hosts/:host_id/launch-intents", FleetHostController, :intents)
    post("/fleet-hosts/:host_id/launch-intents/:id/reserve", FleetHostController, :reserve)
    post("/fleet-hosts/:host_id/launch-intents/:id/report", FleetHostController, :report)
    get("/agents/:id/scope", APIController, :seat_scope)
    put("/agents/:id/scope", APIController, :set_seat_scope)
    get("/availability", APIController, :availability)
    post("/availability", APIController, :set_availability)
    post("/messages/task-orders", APIController, :broadcast_orders)
    get("/auth/observations", AgentTokenController, :report)
    get("/agents/:id/tokens", AgentTokenController, :list)
    post("/agents/:id/tokens/:action", AgentTokenController, :mutate)
    get("/agents", APIController, :agents)
    post("/agents/register", APIController, :register)
    post("/agents/:id/heartbeat", APIController, :heartbeat)
    post("/agents/:id/retire", APIController, :retire)
    post("/agents/:id/restore", APIController, :restore)
    get("/agents/:id", APIController, :agent)
    get("/tasks", APIController, :tasks)
    get("/settings/archive", CaptainController, :settings)
    patch("/settings/archive", CaptainController, :save)
    post("/tasks/:id/archive", CaptainController, :archive)
    post("/tasks/:id/restore", CaptainController, :restore)
    post("/tasks", APIController, :create)
    get("/settings/outbound-webhooks", OutboundWebhookController, :readiness)
    get("/outbound-webhooks/deliveries", OutboundWebhookController, :deliveries)
    get("/outbound-webhooks/deliveries/:id/attempts", OutboundWebhookController, :attempts)
    post("/outbound-webhooks/replay", OutboundWebhookController, :replay)
    get("/settings/coordinator-triage", CoordinatorTriageController, :show)
    put("/settings/coordinator-triage", CoordinatorTriageController, :replace)
    get("/messages/export", APIController, :export_messages)
    get("/messages/:id/triage", APIController, :message_triage)
    get("/messages/:id", APIController, :message)
    get("/messages", APIController, :messages)
    post("/messages", APIController, :send_message)
    post("/messages/:id/read", APIController, :read_message)
    get("/tasks/:id/documents", APIController, :documents)
    post("/tasks/:id/documents", APIController, :push_document)
    post("/conversations/send", ConversationController, :send)
    get("/conversations/reads", ConversationController, :reads)
    get("/conversations/diagnostics", ConversationController, :diagnostics)
    get("/conversations/sends", ConversationController, :sends)
    get("/conversations/sends/:msg_id", ConversationController, :send_status)
    post("/conversations/sends/:msg_id/resolve", ConversationController, :resolve_send)

    post(
      "/conversations/coverage/:agent_id/:channel_id",
      ConversationController,
      :report_coverage
    )

    get("/conversations/coverage/:agent_id/:channel_id", ConversationController, :coverage)
    get("/tasks/:id", APIController, :task)
    patch("/tasks/:id", APIController, :edit)
    post("/tasks/:id/:action", APIController, :mutate)
  end
end
