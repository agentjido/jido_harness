defmodule Jido.Harness.AdapterTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.{ACPAgentSpec, Error, ProviderStatus, Registry, RequestResolver}
  alias Jido.Harness.Adapters.{Claude, Codex, Gemini, Kimi, Omp, Zai}

  @profiles %{
    amp: {"amp-acp", :adapter, "amp-acp@0.14.0", []},
    antigravity: {"refined-antigravity-acp", :adapter, "@simonepri/refined-antigravity-acp@1.6.3", []},
    antigravity_native: {"agy", :native, nil, ["acp", "--stdio"]},
    claude: {"claude-agent-acp", :adapter, "@agentclientprotocol/claude-agent-acp@0.70.0", []},
    codex: {"codex-acp", :adapter, "@agentclientprotocol/codex-acp@2.10.0", []},
    cursor: {"cursor-agent", :native, nil, ["acp"]},
    gemini: {"gemini", :native, nil, ["--acp"]},
    grok: {"grok", :native, nil, ["agent", "stdio"]},
    kimi: {"kimi", :native, nil, ["acp"]},
    omp: {"omp", :native, nil, ["acp"]},
    opencode: {"opencode", :native, nil, ["acp"]},
    pi: {"pi-acp", :adapter, "pi-acp@0.0.33", []},
    zai: {"claude-agent-acp", :adapter, "@agentclientprotocol/claude-agent-acp@0.70.0", []}
  }

  test "every built-in declares one validated ACP entry point" do
    Enum.each(@profiles, fn {provider, {executable, source, package, argv}} ->
      assert {:ok, spec} = Registry.spec(provider)

      assert %ACPAgentSpec{
               executable: ^executable,
               source: ^source,
               package: ^package,
               argv: ^argv
             } = spec.acp_agent
    end)
  end

  test "Cursor declares its ACP login method and bounded normalized options" do
    assert {:ok, spec} = Registry.spec(:cursor)
    assert spec.acp_agent.auth_method == "cursor_login"
    assert spec.normalized_options == [:provider_session_id, :mcp_config]
    assert spec.acp_agent.capabilities.load_session
    refute spec.acp_agent.capabilities.dynamic_model
    refute spec.acp_agent.capabilities.multimodal
  end

  test "ACP profiles expose only options that their ACP entry point supports" do
    assert {:ok, request} =
             RequestResolver.resolve(:codex, %{
               prompt: "review",
               model: "gpt-5",
               approval_mode: :auto_approve,
               sandbox_mode: :read_only,
               attachments: []
             })

    assert request.model == "gpt-5"

    assert {:error, %Error{provider: :codex, details: %{field: :system_prompt}}} =
             RequestResolver.resolve(:codex, %{prompt: "review", system_prompt: "legacy direct flag"})

    assert {:error, %Error{provider: :grok, details: %{field: :model}}} =
             RequestResolver.resolve(:grok, %{prompt: "review", model: "legacy direct flag"})

    assert {:error, %Error{provider: :pi, details: %{field: :attachments}}} =
             RequestResolver.resolve(:pi, %{prompt: "review", attachments: ["image.png"]})
  end

  test "omp exposes native ACP controls and rejects unsupported direct CLI options" do
    assert {:ok, spec} = Registry.spec(:omp)
    assert spec.acp_agent.capabilities.load_session
    assert spec.acp_agent.capabilities.multimodal
    assert spec.acp_agent.capabilities.dynamic_configuration
    assert spec.acp_agent.capabilities.mcp

    assert {:ok, _request} =
             RequestResolver.resolve(:omp, %{prompt: "review", model: "provider/model", reasoning_effort: :xhigh})

    assert {:error, %Error{provider: :omp, details: %{field: :system_prompt}}} =
             RequestResolver.resolve(:omp, %{prompt: "review", system_prompt: "unsupported"})

    assert Omp.acp_configuration(%{model: "provider/model", reasoning_effort: :high}) ==
             %{model: "provider/model", thinking: :high}
  end

  test "only ACP-specific Z.AI provider options remain" do
    assert {:ok, request} =
             RequestResolver.resolve(:zai, %{
               prompt: "review",
               provider_options: %{base_url: "https://api.z.ai/api/anthropic"}
             })

    assert request.provider_options.base_url == "https://api.z.ai/api/anthropic"

    assert {:error, %Error{details: %{key: :fallback_model}}} =
             RequestResolver.resolve(:zai, %{prompt: "review", provider_options: %{fallback_model: "legacy"}})
  end

  describe "status without a provider CLI" do
    setup do
      directory = Path.join(System.tmp_dir!(), "jido-harness-adapter-status-#{System.unique_integer([:positive])}")
      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf!(directory) end)

      fake_cli = Path.join(directory, "fake-cli")
      File.write!(fake_cli, "#!/bin/sh\necho \"7.1.0 (fake provider)\"\necho second line\n")
      File.chmod!(fake_cli, 0o755)

      {:ok, missing: Path.join(directory, "not-installed"), fake_cli: fake_cli}
    end

    test "configured paths that do not exist report the CLI as not installed", %{missing: missing} do
      for adapter <- [Claude, Codex, Gemini, Kimi, Zai] do
        assert {:ok, %ProviderStatus{} = status} = adapter.status(%{cli_path: missing})
        assert status.provider == adapter.spec().provider
        assert status.installed == false
        assert status.compatible == false
        assert status.smoke_ready == false
        assert status.executable == nil
        assert %Error{category: :process, message: "executable not found"} = status.error
        assert status.capabilities == adapter.spec().capabilities
      end
    end

    test "an installed CLI reports its first version line and is ready", %{fake_cli: fake_cli} do
      assert {:ok, status} = Codex.status(%{"cli_path" => fake_cli})
      assert status.installed and status.compatible and status.smoke_ready
      assert status.version == "7.1.0 (fake provider)"
      assert status.executable == fake_cli
    end

    test "Z.AI counts configured credentials as authenticated", %{missing: missing, fake_cli: fake_cli} do
      assert {:ok, %{authenticated: true, smoke_ready: true}} = Zai.status(%{cli_path: fake_cli, api_key: "zai-key"})

      assert {:ok, %{authenticated: true, installed: false, smoke_ready: false}} =
               Zai.status(%{cli_path: missing, env: %{"ZAI_API_KEY" => "zai-key"}})

      assert {:ok, %{authenticated: true}} =
               Zai.status(%{"env" => %{ANTHROPIC_AUTH_TOKEN: "token"}, cli_path: missing})

      ambient = if System.get_env("ZAI_API_KEY") in [nil, ""], do: :unknown, else: true

      assert {:ok, %{authenticated: ^ambient}} =
               Zai.status(%{cli_path: missing, api_key: "", env: %{"ZAI_API_KEY" => ""}})
    end
  end

  test "npm-installed adapters preview their install recipe in dry-run mode" do
    for {adapter, package} <- [
          {Claude, "@anthropic-ai/claude-code"},
          {Codex, "@openai/codex"},
          {Gemini, "@google/gemini-cli"},
          {Kimi, "@moonshot-ai/kimi-code"},
          {Zai, "@anthropic-ai/claude-code"}
        ] do
      provider = adapter.spec().provider

      assert {:ok,
              %{
                provider: ^provider,
                status: :dry_run,
                recipe: %{executable: "npm", argv: ["install", "-g", ^package], package: ^package}
              }} = adapter.install(%{}, dry_run: true)
    end
  end

  test "Codex maps the normalized sandbox mode onto its ACP mode setting" do
    assert Codex.acp_configuration(%{model: "gpt-5"}) == %{model: "gpt-5"}
    assert Codex.acp_configuration(%{sandbox_mode: :default, model: "gpt-5"}) == %{model: "gpt-5"}
    assert Codex.acp_configuration(%{sandbox_mode: :read_only}) == %{mode: "read-only"}
    assert Codex.acp_configuration(%{sandbox_mode: :workspace_write}) == %{mode: "agent"}
    assert Codex.acp_configuration(%{sandbox_mode: :unrestricted}) == %{mode: "agent-full-access"}
  end

  test "Kimi ignores a malformed configured environment" do
    {:ok, request} = RequestResolver.resolve(:kimi, %{prompt: "review", env_mode: :replace})

    assert {:ok, env} = Kimi.acp_env(request, %{env: "not-a-map"})
    assert env["KIMI_CODE_NO_AUTO_UPDATE"] == "1"
    refute Map.has_key?(env, "KIMI_MODEL_API_KEY")
  end

  describe "Z.AI ACP environment" do
    test "uses explicit options before configuration and clears competing credentials" do
      request = zai_request(%{provider_options: %{base_url: "https://proxy.example", api_timeout_ms: 2_500}})

      assert {:ok, env} = Zai.acp_env(request, %{api_key: "configured-key", base_url: "https://ignored.example"})

      assert env["ANTHROPIC_BASE_URL"] == "https://proxy.example"
      assert env["API_TIMEOUT_MS"] == "2500"
      assert env["ANTHROPIC_AUTH_TOKEN"] == "configured-key"
      assert env["ANTHROPIC_API_KEY"] == nil
      assert env["CLAUDE_AGENT_OAUTH_TOKEN"] == nil
      assert env["ZAI_API_KEY"] == nil
    end

    test "parses a string timeout and defaults an unbounded run to the largest timer" do
      assert {:ok, %{"API_TIMEOUT_MS" => "4000", "ANTHROPIC_BASE_URL" => "https://api.z.ai/api/anthropic"}} =
               Zai.acp_env(zai_request(%{env: %{"API_TIMEOUT_MS" => "4000"}}), %{"env" => "not-a-map"})

      assert {:ok, %{"API_TIMEOUT_MS" => "2147483647", "ANTHROPIC_AUTH_TOKEN" => nil}} =
               Zai.acp_env(zai_request(%{}), %{})

      assert {:ok, %{"API_TIMEOUT_MS" => "9000"}} = Zai.acp_env(zai_request(%{runtime_timeout_ms: 9_000}), %{})
    end

    test "rejects a blank base URL, a non-positive timeout, and an empty API key" do
      assert {:error,
              %Error{category: :validation, provider: :zai, message: "Z.AI base_url must be a non-empty string"}} =
               Zai.acp_env(zai_request(%{provider_options: %{base_url: "  "}}), %{})

      assert {:error, %Error{message: "Z.AI base_url must be a non-empty string"}} =
               Zai.acp_env(zai_request(%{}), %{base_url: 42})

      for timeout <- ["0", "12s", -5, 1.5] do
        assert {:error, %Error{provider: :zai, message: "Z.AI api_timeout_ms must be :infinity or a positive integer"}} =
                 Zai.acp_env(zai_request(%{}), %{api_timeout_ms: timeout})
      end

      assert {:error, %Error{provider: :zai, message: "Z.AI API key must be a non-empty string"}} =
               Zai.acp_env(zai_request(%{}), %{api_key: ""})

      assert {:error, %Error{message: "Z.AI API key must be a non-empty string"}} =
               Zai.acp_env(zai_request(%{}), %{"api_key" => 123})
    end

    defp zai_request(attrs) do
      {:ok, request} = RequestResolver.resolve(:zai, Map.merge(%{prompt: "review", env_mode: :replace}, attrs))
      request
    end
  end
end
