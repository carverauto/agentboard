import Config

# Enforcement is opt-in so existing private deployments can migrate credentials
# before enabling it. Never expose an off/observe deployment to the Internet.
auth_mode = System.get_env("AGENTBOARD_AUTH_MODE", "off")

if auth_mode not in ["off", "observe", "enforce"],
  do: raise("AGENTBOARD_AUTH_MODE must be off, observe, or enforce")

config :agentboard, :agent_auth_mode, auth_mode

# Human authentication is independent of agent bearer authentication. Both must
# be enabled before exposing the full application outside a trusted network.
frontend_mode = System.get_env("AGENTBOARD_FRONTEND_AUTH_MODE", "off")

if frontend_mode not in ["off", "cloudflare_access"],
  do: raise("AGENTBOARD_FRONTEND_AUTH_MODE must be off or cloudflare_access")

# One boolean flag parser: every feature flag accepts the same truthy values.
env_flag = fn name -> System.get_env(name, "false") in ["true", "1"] end

allowlist = fn name ->
  System.get_env(name, "") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
end

frontend_ttl =
  case Integer.parse(System.get_env("AGENTBOARD_FRONTEND_SESSION_TTL_SECONDS", "300")) do
    {ttl, ""} when ttl >= 1 and ttl <= 300 -> ttl
    _ -> raise("AGENTBOARD_FRONTEND_SESSION_TTL_SECONDS must be between 1 and 300")
  end

config :agentboard, :frontend_auth,
  mode: frontend_mode,
  issuer: System.get_env("AGENTBOARD_ACCESS_ISSUER"),
  audience: System.get_env("AGENTBOARD_ACCESS_AUDIENCE"),
  jwks_file: System.get_env("AGENTBOARD_ACCESS_JWKS_FILE"),
  allowed_emails: allowlist.("AGENTBOARD_FRONTEND_ALLOWED_EMAILS"),
  allowed_subjects: allowlist.("AGENTBOARD_FRONTEND_ALLOWED_SUBJECTS"),
  session_ttl_seconds: frontend_ttl

# Board remains primary unless an explicitly selected transport passes its gate.
config :agentboard, :message_mode, System.get_env("AGENTBOARD_MESSAGE_MODE", "board")

config :agentboard, :coordinator_id, System.get_env("AGENTBOARD_COORDINATOR_ID")
config :agentboard, :captain_token, System.get_env("AGENTBOARD_CAPTAIN_TOKEN")

# Default-off conflict policy; provider observation remains independently enabled.
conflict_mode = System.get_env("AGENTBOARD_CONFLICT_ROUTING_MODE", "disabled")

if conflict_mode not in ~w(disabled dry_run apply),
  do: raise("AGENTBOARD_CONFLICT_ROUTING_MODE must be disabled, dry_run or apply")

config :agentboard, :conflict_routing_mode, conflict_mode

for {key, variable, default, range} <- [
      {:queue_limit, "AGENTBOARD_QUEUE_LIMIT", "2", 1..100},
      {:conflict_deadline_seconds, "AGENTBOARD_CONFLICT_DEADLINE_SECONDS", "2700", 60..86400},
      {:idle_continuation_delay_seconds, "AGENTBOARD_IDLE_CONTINUATION_DELAY_SECONDS", "600",
       60..86400}
    ] do
  case Integer.parse(System.get_env(variable, default)) do
    {value, ""} ->
      if value in range,
        do: config(:agentboard, key, value),
        else: raise("#{variable} is outside its supported range")

    _ ->
      raise("#{variable} must be an integer")
  end
end

# GitHub hook secret is separate from agent/captain/worker capabilities. Intake
# and recovery stay behind the existing PR observation flag.
config :agentboard,
       :workflow_webhook_secret_file,
       System.get_env("AGENTBOARD_WORKFLOW_WEBHOOK_SECRET_FILE")

config :agentboard,
       :workflow_repositories,
       System.get_env(
         "AGENTBOARD_WORKFLOW_REPOSITORIES",
         "carverauto/agentboard,carverauto/serviceradar"
       )
       |> String.split(",", trim: true)
       |> Enum.map(&String.trim/1)
       |> Enum.take(20)

# Signed outbound webhooks (#153). Default off and dispatch paused; the targets
# manifest and signing keys are operator-mounted files and never inline values.
config :agentboard, :outbound_webhooks,
  enabled: env_flag.("AGENTBOARD_OUTBOUND_WEBHOOKS_ENABLED"),
  paused: System.get_env("AGENTBOARD_OUTBOUND_WEBHOOKS_PAUSED", "true") not in ["false", "0"],
  targets_file: System.get_env("AGENTBOARD_OUTBOUND_WEBHOOK_TARGETS_FILE"),
  secrets_dir: System.get_env("AGENTBOARD_OUTBOUND_WEBHOOK_SECRETS_DIR"),
  ca_file: System.get_env("AGENTBOARD_OUTBOUND_WEBHOOK_CA_FILE")

# Inventory catch-up only. Provider observation and CI gates are separate stages.
config :agentboard,
       :pr_discovery_enabled,
       env_flag.("AGENTBOARD_PR_DISCOVERY_ENABLED")

# Registered-branch recovery uses the existing discovery queue and provider
# budget. Keep disabled until its separate rollout is authorized.
config :agentboard,
       :publication_recovery_enabled,
       env_flag.("AGENTBOARD_PUBLICATION_RECOVERY_ENABLED")

# Independent scheduler/poll queues; keep off until provider/delivery acceptance.
config :agentboard,
       :pr_observation_enabled,
       env_flag.("AGENTBOARD_PR_OBSERVATION_ENABLED")

# Outbound Mattermost lifecycle bridge; keep off until bot/channel enablement.
config :agentboard,
       :mattermost_bridge_enabled,
       env_flag.("AGENTBOARD_MATTERMOST_BRIDGE_ENABLED")

# Non-secret bridge destination pins. The bot token is a secret reference and
# never belongs in config: prefer a token file, fall back to the environment.
config :agentboard,
       :mattermost_base_url,
       System.get_env("AGENTBOARD_MATTERMOST_BASE_URL")

config :agentboard,
       :mattermost_board_channel_id,
       System.get_env("AGENTBOARD_MATTERMOST_BOARD_CHANNEL_ID")

# Seat coordination channel: the Mattermost channel seats read and post in
# at every check-in (`agentboard chat read|send --coordination`). Required
# whenever Mattermost is configured (base URL or the outbound bridge), and
# published in meta as coordination_channel. A server with no Mattermost
# integration leaves it unset; meta then publishes null.
mattermost_configured =
  env_flag.("AGENTBOARD_MATTERMOST_BRIDGE_ENABLED") or
    String.trim(System.get_env("AGENTBOARD_MATTERMOST_BASE_URL") || "") != ""

coordination_channel_id =
  case System.get_env("AGENTBOARD_COORDINATION_CHANNEL_ID", "") |> String.trim() do
    "" ->
      if mattermost_configured,
        do:
          raise(
            "AGENTBOARD_COORDINATION_CHANNEL_ID is required because Mattermost is configured (AGENTBOARD_MATTERMOST_BASE_URL is set or AGENTBOARD_MATTERMOST_BRIDGE_ENABLED is on). Set it to the 26-character coordination channel ID."
          ),
        else: nil

    id ->
      if Regex.match?(~r/\A[a-z0-9]{26}\z/, id),
        do: id,
        else:
          raise("AGENTBOARD_COORDINATION_CHANNEL_ID must be a 26-character Mattermost channel ID")
  end

config :agentboard, :coordination_channel_id, coordination_channel_id

config :agentboard,
       :mattermost_bot_token_file,
       System.get_env("AGENTBOARD_MATTERMOST_BOT_TOKEN_FILE")

config :agentboard,
       :mattermost_bot_token,
       System.get_env("AGENTBOARD_MATTERMOST_BOT_TOKEN")

config :agentboard,
       :mattermost_ca_file,
       System.get_env("AGENTBOARD_MATTERMOST_CA_FILE")

config :agentboard,
       :mattermost_request_timeout_ms,
       String.to_integer(System.get_env("AGENTBOARD_MATTERMOST_REQUEST_TIMEOUT_MS", "10000"))

config :agentboard,
       :mattermost_channel_allowlist,
       System.get_env("AGENTBOARD_MATTERMOST_CHANNEL_ALLOWLIST", "")

# Phase 2 elastic per-agent bots: the provisioner credential creates bots
# and the cloak key encrypts their tokens. Both are secret references
# only; absent means everything stays on phase 1 (shared bot).
config :agentboard,
       :mattermost_provisioner_token_file,
       System.get_env("AGENTBOARD_MATTERMOST_PROVISIONER_TOKEN_FILE")

config :agentboard,
       :mattermost_provisioner_token,
       System.get_env("AGENTBOARD_MATTERMOST_PROVISIONER_TOKEN")

config :agentboard,
       :mattermost_team_id,
       System.get_env("AGENTBOARD_MATTERMOST_TEAM_ID")

config :agentboard,
       :mattermost_agent_bot_channel_ids,
       System.get_env("AGENTBOARD_MATTERMOST_AGENT_BOT_CHANNEL_IDS", "")

# Phase 1 private recipient routes: the shared bot owns one private channel
# per recipient agent in AGENTBOARD_MATTERMOST_TEAM_ID. Off by default; private
# notices captured while off stay parked and are never replayed later.
config :agentboard,
       :mattermost_private_routes_enabled,
       env_flag.("AGENTBOARD_MATTERMOST_PRIVATE_ROUTES_ENABLED")

# Outbound chat spool body retention in seconds (default one day, max 30 days).
chat_spool_ttl =
  case Integer.parse(System.get_env("AGENTBOARD_CHAT_SPOOL_TTL_S", "86400")) do
    {seconds, ""} when seconds >= 1 and seconds <= 2_592_000 ->
      seconds

    _ ->
      raise "AGENTBOARD_CHAT_SPOOL_TTL_S must be an integer between 1 and 2592000"
  end

config :agentboard, :chat_spool_ttl_s, chat_spool_ttl

decode_cloak_key = fn contents, source ->
  case Base.decode64(contents) do
    {:ok, key} when byte_size(key) == 32 ->
      key

    _ when byte_size(contents) == 32 ->
      contents

    _ ->
      raise "#{source} must hold 32 raw bytes or base64 thereof"
  end
end

cloak_key =
  case System.get_env("AGENTBOARD_MATTERMOST_CLOAK_KEY_FILE") do
    nil ->
      case System.get_env("AGENTBOARD_MATTERMOST_CLOAK_KEY") do
        nil -> :crypto.strong_rand_bytes(32)
        "" -> :crypto.strong_rand_bytes(32)
        env -> decode_cloak_key.(String.trim(env), "AGENTBOARD_MATTERMOST_CLOAK_KEY")
      end

    "" ->
      :crypto.strong_rand_bytes(32)

    file ->
      decode_cloak_key.(
        file |> File.read!() |> String.trim(),
        "AGENTBOARD_MATTERMOST_CLOAK_KEY_FILE"
      )
  end

config :agentboard, Agentboard.Vault,
  ciphers: [
    default: {
      Cloak.Ciphers.AES.GCM,
      tag: "AES.GCM.V1", key: cloak_key, iv_length: 12
    }
  ]

config :agentboard,
       :mattermost_cloak_key,
       System.get_env("AGENTBOARD_MATTERMOST_CLOAK_KEY")

config :agentboard,
       :public_board_url,
       System.get_env("AGENTBOARD_PUBLIC_BOARD_URL")

# Only operator-configured destinations receive credentials; provider URLs never do.
config :agentboard, :github,
  api_url: System.get_env("AGENTBOARD_GITHUB_API_URL", "https://api.github.com"),
  token: System.get_env("GITHUB_TOKEN"),
  ca_file: System.get_env("AGENTBOARD_GITHUB_CA_FILE")

# Work intake is off by default and fully disabled while off: its routes are
# unavailable and its outbox queue and sweep do not run. Its GitHub credential
# is separate from the read-only CI observer token and is used only to create
# and find issues in the captain-listed intake repositories.
intake_repositories =
  System.get_env("AGENTBOARD_INTAKE_REPOSITORIES", "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
  |> Enum.map(fn repository ->
    # Same canonical form as seat scopes: owner/repo, lowercased.
    if byte_size(repository) <= 256 and
         Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9_.-]+\z/, repository) and
         List.last(String.split(repository, "/")) not in [".", ".."],
       do: String.downcase(repository),
       else: raise("AGENTBOARD_INTAKE_REPOSITORIES entries must be owner/repo")
  end)
  |> Enum.uniq()

config :agentboard,
       :intake_enabled,
       System.get_env("AGENTBOARD_INTAKE_ENABLED", "false") == "true"

config :agentboard, :intake_repositories, intake_repositories

# Mattermost `/board` slash command over intake. The token is the slash
# command's own secret (file preferred, re-read per request); the filer list
# maps Mattermost user IDs to registered board identities as
# `user_id=agent_id` pairs. An unlisted user files nothing.
config :agentboard,
       :mattermost_slash_token_file,
       System.get_env("AGENTBOARD_MATTERMOST_SLASH_TOKEN_FILE")

config :agentboard,
       :mattermost_slash_token,
       System.get_env("AGENTBOARD_MATTERMOST_SLASH_TOKEN")

slash_filers =
  System.get_env("AGENTBOARD_MATTERMOST_SLASH_FILERS", "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
  |> Map.new(fn entry ->
    case String.split(entry, "=", parts: 2) do
      [user_id, agent_id] ->
        if Regex.match?(~r/\A[a-z0-9]{26}\z/, user_id) and
             Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,127}\z/, agent_id),
           do: {user_id, agent_id},
           else: raise("AGENTBOARD_MATTERMOST_SLASH_FILERS entries must be user_id=agent_id")

      _ ->
        raise("AGENTBOARD_MATTERMOST_SLASH_FILERS entries must be user_id=agent_id")
    end
  end)

config :agentboard, :mattermost_slash_filers, slash_filers

config :agentboard, :intake_github,
  api_url: System.get_env("AGENTBOARD_GITHUB_API_URL", "https://api.github.com"),
  token: System.get_env("AGENTBOARD_INTAKE_GITHUB_TOKEN"),
  token_file: System.get_env("AGENTBOARD_INTAKE_GITHUB_TOKEN_FILE"),
  ca_file: System.get_env("AGENTBOARD_GITHUB_CA_FILE")

config :agentboard, :rate_limits,
  ip: String.to_integer(System.get_env("API_RATE_LIMIT_IP", "120")),
  agent: String.to_integer(System.get_env("API_RATE_LIMIT_AGENT", "60")),
  window_ms: 60_000,
  max_buckets: 20_000,
  watch_ip: String.to_integer(System.get_env("API_WATCH_LIMIT_IP", "20")),
  watch_agent: String.to_integer(System.get_env("API_WATCH_LIMIT_AGENT", "5")),
  max_watches: 1_000,
  intake: String.to_integer(System.get_env("API_RATE_LIMIT_INTAKE", "30"))

config :agentboard, :roster, stale_after: System.get_env("AGENTBOARD_ROSTER_STALE_AFTER", "20m")

database_url = System.get_env("DATABASE_URL")

if database_url do
  params =
    for {key, value} <- URI.decode_query(URI.parse(database_url).query || ""),
        into: %{} do
      {String.downcase(key), String.downcase(String.trim(value))}
    end

  if Map.get(params, "ssl", "") in ["false", "0", "no", "off", "disable"] or
       Map.get(params, "sslmode", "") in ["disable", "allow", "prefer"] do
    raise "DATABASE_URL must keep TLS certificate verification enabled; refusing to start"
  end
end

host =
  if database_url,
    do: URI.parse(database_url).host,
    else: System.get_env("DATABASE_HOST", "agentboard-db-rw.agentboard.svc.cluster.local")

ca_file = System.get_env("DATABASE_CA_FILE", "/etc/agentboard/db-ca/ca.crt")

database =
  if database_url do
    [url: database_url]
  else
    [
      hostname: host,
      port: String.to_integer(System.get_env("DATABASE_PORT", "5432")),
      database: System.get_env("DATABASE_NAME", "agentboard"),
      username: System.get_env("DATABASE_USER", "agentboard"),
      password: System.get_env("DATABASE_PASSWORD")
    ]
  end

config :agentboard,
       Agentboard.Repo,
       database ++
         [
           pool_size: String.to_integer(System.get_env("POOL_SIZE", "10")),
           ssl: [
             verify: :verify_peer,
             cacertfile: String.to_charlist(ca_file),
             server_name_indication: String.to_charlist(host),
             customize_hostname_check: [
               match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
             ]
           ],
           show_sensitive_data_on_connection_error: false
         ]

if config_env() == :prod do
  config :agentboard, AgentboardWeb.Endpoint,
    server: env_flag.("PHX_SERVER"),
    url: [
      host: System.get_env("PHX_HOST", "localhost"),
      port: 443,
      scheme: "https"
    ],
    http: [ip: {0, 0, 0, 0}, port: String.to_integer(System.get_env("PORT", "4000"))],
    secret_key_base: System.fetch_env!("SECRET_KEY_BASE")
end

config :agentboard,
       :cooperation_enabled,
       env_flag.("AGENTBOARD_COOPERATION_ENABLED")

# Idle/no-findings continuation is a separate opt-in on top of cooperation;
# enabling cooperation alone never starts continuation reminders.
config :agentboard,
       :idle_continuation_enabled,
       env_flag.("AGENTBOARD_IDLE_CONTINUATION_ENABLED")

# Approval records alone never activate native connection authority. No deployed
# configuration is changed here; fixture tests enable only their isolated server.
config :agentboard,
       :native_authority_enabled,
       env_flag.("AGENTBOARD_NATIVE_AUTHORITY_ENABLED")

# Preserve invalid entries so policy classification fails closed instead of applying defaults.
ci_policies =
  case Jason.decode(System.get_env("AGENTBOARD_CI_POLICIES") || "{}") do
    {:ok, policies} when is_map(policies) -> policies
    _ -> %{}
  end

config :agentboard, :ci_policies, ci_policies

# Shared-bot inbound is a separate opt-in; deploying code does not activate chat cutover.
config :agentboard,
       :mattermost_inbound_enabled,
       env_flag.("AGENTBOARD_MATTERMOST_INBOUND_ENABLED")

config :agentboard, :mattermost_inbound_repo, System.get_env("AGENTBOARD_MATTERMOST_INBOUND_REPO")
# Unset means each worker's enrollment time. An explicit non-negative epoch
# cutoff permits an operator-approved bounded historical bootstrap.
history_start =
  case System.get_env("AGENTBOARD_MATTERMOST_INBOUND_HISTORY_START_MS") do
    nil ->
      nil

    value ->
      case Integer.parse(value) do
        {stamp, ""} when stamp >= 0 -> stamp
        _ -> :invalid
      end
  end

config :agentboard, :mattermost_inbound_history_start_ms, history_start

config :agentboard,
       :decision_cleanup_enabled,
       env_flag.("AGENTBOARD_DECISION_CLEANUP_ENABLED")

# Presentation-only opt-in. This never activates provider collection or cooperation.
config :agentboard,
       :branch_flow_enabled,
       env_flag.("AGENTBOARD_BRANCH_FLOW_ENABLED")

# Typed decision chat routing is unset by default and never activates participation.
config :agentboard,
       :coordinator_chat_channel_id,
       System.get_env("AGENTBOARD_COORDINATOR_CHAT_CHANNEL_ID")

# Deterministic backlog refill (issue #170). Default off; when off, no refill
# job runs, no assignment or claim-deadline return is written, and captain
# activations are only recorded. Each fleet also needs `fleet activate`.
config :agentboard,
       :refill_enabled,
       env_flag.("AGENTBOARD_REFILL_ENABLED")

# Seat supply (schema 47). Default off; when off, no launch intent is written
# and hosts can reserve none. Each fleet also needs `fleet activate` with
# requested and maximum seats, and each host a captain enrollment.
config :agentboard,
       :seat_supply_enabled,
       env_flag.("AGENTBOARD_SEAT_SUPPLY_ENABLED")

# Labels that refill sends only to seats whose managed scope names them.
config :agentboard,
       :refill_restricted_labels,
       System.get_env("AGENTBOARD_REFILL_RESTRICTED_LABELS", "security")
       |> String.split(",", trim: true)
       |> Enum.map(&String.trim/1)
       |> Enum.reject(&(&1 == ""))

# Default no-answer. Only the exact apply string enables approved active policy execution.
config :agentboard,
       :decision_policy_mode,
       System.get_env("AGENTBOARD_DECISION_POLICY_MODE", "dry_run")
