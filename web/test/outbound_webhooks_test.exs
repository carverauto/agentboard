defmodule Agentboard.OutboundWebhooksTest do
  use ExUnit.Case, async: false
  alias Agentboard.OutboundWebhooks
  alias Agentboard.OutboundWebhooks.{Config, Destination, KeyFile, Signature}

  setup do
    root = Path.join(System.tmp_dir!(), "obw-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    # Ephemeral key generated per run; never a committed fixture value.
    {:ok, root: root, key: :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)}
  end

  # Kubernetes Secret volume layout: name -> ..data/name, ..data -> ..<timestamp>.
  defp projected(root, name, key, mode \\ 0o440) do
    stamp = Path.join(root, "..2026_11_28_00_00_00.000000001")
    File.mkdir_p!(stamp)
    File.write!(Path.join(stamp, name), key <> "\n")
    File.chmod!(Path.join(stamp, name), mode)
    File.ln_s!("..2026_11_28_00_00_00.000000001", Path.join(root, "..data"))
    File.ln_s!(Path.join("..data", name), Path.join(root, name))
    Path.join(root, name)
  end

  describe "trusted-root key file" do
    test "accepts the projected Kubernetes Secret layout", %{root: root, key: key} do
      assert {:ok, ^key} = KeyFile.read(projected(root, "coordinator", key), root)
    end

    test "rejects a symlink that escapes the trusted root", %{root: root, key: key} do
      outside = Path.join(System.tmp_dir!(), "obw-outside-#{System.unique_integer([:positive])}")
      File.write!(outside, key)
      on_exit(fn -> File.rm(outside) end)
      File.ln_s!(outside, Path.join(root, "escape"))
      File.ln_s!("../" <> Path.basename(outside), Path.join(root, "relative-escape"))
      assert {:error, :signing_unavailable} = KeyFile.read(Path.join(root, "escape"), root)

      assert {:error, :signing_unavailable} =
               KeyFile.read(Path.join(root, "relative-escape"), root)

      assert {:error, :signing_unavailable} = KeyFile.read(outside, root)
    end

    test "rejects writable, short, dangling and looping keys", %{root: root, key: key} do
      File.write!(Path.join(root, "writable"), key)
      File.chmod!(Path.join(root, "writable"), 0o666)
      File.write!(Path.join(root, "short"), "too-short")
      File.ln_s!("missing", Path.join(root, "dangling"))
      File.ln_s!("loop-b", Path.join(root, "loop-a"))
      File.ln_s!("loop-a", Path.join(root, "loop-b"))

      for name <- ~w(writable short dangling loop-a) do
        assert {:error, :signing_unavailable} = KeyFile.read(Path.join(root, name), root), name
      end
    end

    test "rejects parent components that could erase an escaping hop", %{root: root, key: key} do
      File.write!(Path.join(root, "inside"), key)
      File.chmod!(Path.join(root, "inside"), 0o440)
      File.ln_s!(System.tmp_dir!(), Path.join(root, "away"))
      File.ln_s!(Path.join([root, "away", "..", "inside"]), Path.join(root, "hidden"))
      assert {:ok, ^key} = KeyFile.read(Path.join(root, "inside"), root)
      assert {:error, :signing_unavailable} = KeyFile.read(Path.join(root, "hidden"), root)

      assert {:error, :signing_unavailable} = KeyFile.read(root <> "/away/../inside", root)
    end

    test "strips exactly one trailing newline", %{root: root, key: key} do
      File.write!(Path.join(root, "two"), key <> "\n\n")
      assert {:ok, value} = KeyFile.read(Path.join(root, "two"), root)
      assert value == key <> "\n"
    end
  end

  describe "signature" do
    test "matches an independent Stripe-compatible HMAC over timestamp.body", %{key: key} do
      body = ~s({"id":"e"})
      header = Signature.header(key, body, 1_700_000_000)

      expected =
        :crypto.mac(:hmac, :sha256, key, "1700000000." <> body) |> Base.encode16(case: :lower)

      assert header == "t=1700000000,v1=" <> expected
      assert Signature.verify(key, body, header, 1_700_000_100)
    end

    test "matches the published test vector" do
      body =
        ~s({"schema_version":1,"id":"00000000-0000-8000-8000-000000000001","type":"decision.created"})

      assert Signature.header("test-vector-key-not-a-secret-0123456789", body, 1_795_900_000) ==
               "t=1795900000,v1=a887fb301ea0acbac4d1a7f494415a7a92f94349bbd4e092403bcadd903a2cc2"
    end

    test "rejects altered bytes, other keys and stale timestamps", %{key: key} do
      header = Signature.header(key, "{}", 1_700_000_000)
      refute Signature.verify(key, "{ }", header, 1_700_000_000)
      refute Signature.verify(key <> "x", "{}", header, 1_700_000_000)
      refute Signature.verify(key, "{}", header, 1_700_000_301)
      refute Signature.verify(key, "{}", header <> ",v1=00", 1_700_000_000)
    end
  end

  describe "destination safety" do
    test "rejects private, loopback, link-local, metadata and mapped addresses" do
      for ip <- [
            {127, 0, 0, 1},
            {10, 1, 2, 3},
            {172, 16, 0, 1},
            {192, 168, 1, 1},
            {169, 254, 169, 254},
            {100, 64, 0, 1},
            {0, 0, 0, 0},
            {224, 0, 0, 1},
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {0xFEC0, 0, 0, 0, 0, 0, 0, 1},
            {0x64, 0xFF9B, 1, 0, 0, 0, 0x5DB8, 0xD70E},
            {0xFD00, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
            {0x64, 0xFF9B, 0, 0, 0, 0, 0x0A00, 1}
          ] do
        refute Destination.public?(ip), inspect(ip)
      end

      assert Destination.public?({93, 184, 215, 14})
      assert Destination.public?({0x2606, 0x2800, 0x21F, 0xCB07, 0x6820, 0x80DA, 0xAF6B, 0x8B2C})
    end

    test "fails closed when any resolved address is unsafe" do
      assert {:error, "destination_unsafe"} =
               Destination.admit("rebind.example", fn _ ->
                 {:ok, [{93, 184, 215, 14}, {10, 0, 0, 1}]}
               end)

      assert {:ok, {93, 184, 215, 14}} =
               Destination.admit("ok.example", fn _ -> {:ok, [{93, 184, 215, 14}]} end)

      assert {:error, "dns_failed"} = Destination.admit("none.example", fn _ -> {:ok, []} end)
    end

    test "accepts only exact HTTPS URLs without credentials, query or fragment" do
      assert {:ok, %URI{host: "hooks.example.com", path: "/a"}} =
               Destination.parse("https://hooks.example.com/a")

      for url <-
            ~w(http://hooks.example.com/ https://u:p@hooks.example.com/ https://hooks.example.com/?a=1 https://hooks.example.com/#x https://127.0.0.1/ https://[::1]/ https://localhost/) do
        assert {:error, _} = Destination.parse(url), url
      end
    end
  end

  describe "pinned HTTPS transport" do
    setup do
      {:ok, _} = Application.ensure_all_started(:ssl)
      on_exit(fn -> Application.delete_env(:agentboard, :outbound_webhooks) end)
      :ok
    end

    # Ephemeral CA and receiver certificate for webhook-receiver.test only.
    defp chain(host) do
      san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, String.to_charlist(host)}]}

      # OTP defaults to an EC key with SHA-1, which TLS 1.2/1.3 servers reject.
      opts = [key: {:rsa, 2048, 65_537}, digest: :sha256]

      :public_key.pkix_test_data(%{
        server_chain: %{root: opts, intermediates: [], peer: opts ++ [extensions: [san]]},
        client_chain: %{root: opts, intermediates: [], peer: opts}
      })
    end

    defp trust(%{client_config: client}, root) do
      path = Path.join(root, "ca-#{System.unique_integer([:positive])}.pem")
      pem = Enum.map(client[:cacerts], &{:Certificate, &1, :not_encrypted})
      File.write!(path, :public_key.pem_encode(pem))
      Application.put_env(:agentboard, :outbound_webhooks, ca_file: path)
    end

    defp receiver(%{server_config: server}, response) do
      {:ok, listen} =
        :ssl.listen(
          0,
          server ++ [active: false, reuseaddr: true, ip: {127, 0, 0, 1}, mode: :binary]
        )

      {:ok, {_, port}} = :ssl.sockname(listen)

      task =
        Task.async(fn ->
          try do
            with {:ok, socket} <- :ssl.transport_accept(listen, 5_000),
                 {:ok, socket} <- :ssl.handshake(socket, 5_000) do
              request = read_request(socket, "")
              :ok = :ssl.send(socket, response)
              :ssl.close(socket)
              {:ok, request}
            end
          after
            :ssl.close(listen)
          end
        end)

      {port, task}
    end

    defp read_request(socket, acc) do
      complete? =
        case :binary.split(acc, "\r\n\r\n") do
          [head, body] ->
            [_, length] = Regex.run(~r/content-length: (\d+)/i, head)
            byte_size(body) >= String.to_integer(length)

          _ ->
            false
        end

      if complete? do
        acc
      else
        {:ok, data} = :ssl.recv(socket, 0, 5_000)
        read_request(socket, acc <> data)
      end
    end

    test "dials the pinned address while verifying the configured hostname", %{root: root} do
      data = chain("webhook-receiver.test")
      trust(data, root)
      {port, task} = receiver(data, "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n")
      uri = URI.parse("https://webhook-receiver.test:#{port}/hook")
      body = ~s({"id":"e1"})
      headers = [{"content-type", "application/json"}, {"agentboard-signature", "t=1,v1=00"}]

      assert {:ok, 204, _} =
               Agentboard.OutboundWebhooks.Transport.post(
                 uri,
                 {127, 0, 0, 1},
                 headers,
                 body,
                 5_000
               )

      assert {:ok, request} = Task.await(task)
      assert String.starts_with?(request, "POST /hook HTTP/1.1\r\n")
      assert request =~ ~r/\r\nhost: webhook-receiver\.test:#{port}\r\n/i
      assert request =~ "agentboard-signature: t=1,v1=00"
      assert String.ends_with?(request, "\r\n\r\n" <> body)
    end

    test "fails closed on a certificate for another hostname", %{root: root} do
      data = chain("other-receiver.test")
      trust(data, root)
      {port, task} = receiver(data, "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n")
      uri = URI.parse("https://webhook-receiver.test:#{port}/hook")

      assert {:error, :connect} =
               Agentboard.OutboundWebhooks.Transport.post(uri, {127, 0, 0, 1}, [], "{}", 5_000)

      refute match?({:ok, _}, Task.await(task))
    end

    test "fails closed on an untrusted certificate authority", %{root: root} do
      data = chain("webhook-receiver.test")
      trust(chain("webhook-receiver.test"), root)
      {port, task} = receiver(data, "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n")
      uri = URI.parse("https://webhook-receiver.test:#{port}/hook")

      assert {:error, :connect} =
               Agentboard.OutboundWebhooks.Transport.post(uri, {127, 0, 0, 1}, [], "{}", 5_000)

      refute match?({:ok, _}, Task.await(task))
    end

    test "returns redirects as statuses without following them", %{root: root} do
      data = chain("webhook-receiver.test")
      trust(data, root)

      {port, task} =
        receiver(
          data,
          "HTTP/1.1 302 Found\r\nlocation: https://169.254.169.254/\r\ncontent-length: 0\r\n\r\n"
        )

      uri = URI.parse("https://webhook-receiver.test:#{port}/hook")

      assert {:ok, 302, _} =
               Agentboard.OutboundWebhooks.Transport.post(uri, {127, 0, 0, 1}, [], "{}", 5_000)

      assert {:ok, _} = Task.await(task)
      assert {:permanent, 302, nil} = Agentboard.OutboundWebhooks.classify({:ok, 302, []})
    end
  end

  describe "manifest" do
    setup %{root: root} do
      Application.put_env(:agentboard, :outbound_webhooks,
        enabled: true,
        paused: true,
        secrets_dir: root
      )

      on_exit(fn -> Application.delete_env(:agentboard, :outbound_webhooks) end)
      :ok
    end

    defp target(root, overrides \\ %{}) do
      Map.merge(
        %{
          "id" => "coordinator",
          "url" => "https://hooks.example.com/agentboard",
          "events" => ["decision.created"],
          "key_id" => "k2026-11",
          "secret_file" => Path.join(root, "coordinator")
        },
        overrides
      )
    end

    test "accepts a bounded target and digests every routing input", %{root: root} do
      {:ok, [a]} = Config.parse(Jason.encode!(%{"targets" => [target(root)]}))

      {:ok, [b]} =
        Config.parse(Jason.encode!(%{"targets" => [target(root, %{"key_id" => "k2026-12"})]}))

      assert a.id == "coordinator" and a.revision != b.revision
    end

    test "observes an in-place manifest rewrite of equal length", %{root: root} do
      file = Path.join(root, "targets.json")

      Application.put_env(:agentboard, :outbound_webhooks,
        enabled: true,
        paused: true,
        secrets_dir: root,
        targets_file: file
      )

      File.write!(file, Jason.encode!(%{"targets" => [target(root)]}))
      {:ok, [a]} = Config.targets()
      File.write!(file, Jason.encode!(%{"targets" => [target(root, %{"key_id" => "k2026-12"})]}))
      {:ok, [b]} = Config.targets()
      assert a.key_id == "k2026-11" and b.key_id == "k2026-12"
      assert a.revision != b.revision
    end

    test "refuses unsupported, unknown and unsafe subscriptions", %{root: root} do
      for {overrides, code} <- [
            {%{"events" => ["pr.merged"]}, "event_unsupported"},
            {%{"events" => ["task.assigned"]}, "event_unknown"},
            {%{"url" => "https://10.0.0.1/"}, "destination_unsafe"},
            {%{"secret_file" => "/etc/passwd"}, "secret_file_invalid"},
            {%{"id" => "Bad ID"}, "target_id_invalid"},
            {%{"extra" => true}, "target_invalid"}
          ] do
        assert {:error, ^code} =
                 Config.parse(Jason.encode!(%{"targets" => [target(root, overrides)]}))
      end

      assert {:error, "duplicate_target"} =
               Config.parse(Jason.encode!(%{"targets" => [target(root), target(root)]}))

      assert {:error, "target_count"} = Config.parse(Jason.encode!(%{"targets" => []}))
    end
  end

  describe "payload and policy" do
    test "projects the shared envelope with public references only" do
      id = OutboundWebhooks.event_id("decision.created", "decision", "d1", "42")
      assert id == OutboundWebhooks.event_id("decision.created", "decision", "d1", "42")
      refute id == OutboundWebhooks.event_id("decision.answered", "decision", "d1", "42")

      Application.put_env(:agentboard, :public_board_url, "https://agentboard.example.com/")
      on_exit(fn -> Application.delete_env(:agentboard, :public_board_url) end)

      body =
        OutboundWebhooks.body(
          id,
          "decision.created",
          %{kind: "decision", id: "d1"},
          "42",
          %{decision_id: "d1", task_id: "a task", agent_id: "seat", decision_kind: "merge"},
          ~U[2026-11-28 12:00:00.000000Z],
          "Captain merge decision requested",
          "a task"
        )

      decoded = Jason.decode!(body)

      assert Map.keys(decoded) |> Enum.sort() ==
               ~w(id links occurred_at refs schema_version source summary type)

      assert decoded["source"] == %{"kind" => "decision", "id" => "d1", "version" => "42"}
      assert decoded["links"]["board"] == "https://agentboard.example.com/tasks/a%20task"
      assert String.starts_with?(body, ~s({"schema_version":1,"id":))
    end

    test "classifies responses and bounds backoff" do
      assert {:accepted, 204, nil} = OutboundWebhooks.classify({:ok, 204, []})

      assert {:rate_limited, 429, 3600} =
               OutboundWebhooks.classify({:ok, 429, [{"retry-after", "99999"}]})

      assert {:rate_limited, 429, nil} =
               OutboundWebhooks.classify({:ok, 429, [{"retry-after", "soon"}]})

      assert {:retryable, 503, nil} = OutboundWebhooks.classify({:ok, 503, []})
      assert {:retryable, 408, nil} = OutboundWebhooks.classify({:ok, 408, []})
      assert {:permanent, 301, nil} = OutboundWebhooks.classify({:ok, 301, []})
      assert {:permanent, 401, nil} = OutboundWebhooks.classify({:ok, 401, []})
      assert {:retryable, nil, nil} = OutboundWebhooks.classify({:error, :timeout})

      for n <- 1..12 do
        base = min(60 * Integer.pow(2, n - 1), 3600)
        delay = OutboundWebhooks.backoff(n)
        assert delay >= base and delay <= base + div(base, 5)
      end
    end
  end
end
