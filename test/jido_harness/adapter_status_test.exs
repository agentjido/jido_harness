defmodule Jido.Harness.AdapterStatusTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.{Error, ProviderStatus, RunRequest}

  alias Jido.Harness.Adapters.{
    Amp,
    AntigravityNative,
    Claude,
    Codex,
    Cursor,
    Gemini,
    Grok,
    Kimi,
    Omp,
    OpenCode,
    Pi,
    Zai
  }

  @adapters [Amp, AntigravityNative, Claude, Codex, Cursor, Gemini, Grok, Kimi, Omp, OpenCode, Pi, Zai]

  @npm_recipes %{
    Amp => {:amp, ["install", "-g", "@sourcegraph/amp"]},
    Claude => {:claude, ["install", "-g", "@anthropic-ai/claude-code"]},
    Codex => {:codex, ["install", "-g", "@openai/codex"]},
    Gemini => {:gemini, ["install", "-g", "@google/gemini-cli"]},
    Grok => {:grok, ["install", "-g", "@xai-official/grok"]},
    Kimi => {:kimi, ["install", "-g", "@moonshot-ai/kimi-code"]},
    OpenCode => {:opencode, ["install", "-g", "opencode-ai"]},
    Pi => {:pi, ["install", "-g", "--ignore-scripts", "@earendil-works/pi-coding-agent"]},
    Zai => {:zai, ["install", "-g", "@anthropic-ai/claude-code"]}
  }

  @script_recipes %{
    AntigravityNative => {:antigravity_native, "https://antigravity.google/cli/install.sh"},
    Cursor => {:cursor, "https://cursor.com/install"},
    Omp => {:omp, "https://omp.sh/install"}
  }

  setup do
    directory = Path.join(System.tmp_dir!(), "jido-harness-adapter-status-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, directory: directory}
  end

  test "each adapter reports a configured CLI as installed and compatible without a prompt",
       %{directory: directory} do
    cli = script(directory, "fake-cli", ~s(echo "fake-cli 9.9.9"\necho "--mode Usage: agy acp"))

    for adapter <- @adapters do
      provider = adapter.spec().provider

      assert {:ok,
              %ProviderStatus{
                provider: ^provider,
                installed: true,
                compatible: true,
                version: "fake-cli 9.9.9",
                executable: ^cli,
                error: nil
              } = status} = adapter.status(%{cli_path: cli}),
             inspect(adapter)

      assert status.capabilities == adapter.spec().capabilities
      assert status.smoke_ready == (status.authenticated != false)
    end
  end

  test "missing, failing and incompatible CLIs are not ready", %{directory: directory} do
    missing = Path.join(directory, "missing-cli")

    assert {:ok, %ProviderStatus{installed: false, compatible: false, smoke_ready: false, executable: nil}} =
             Claude.status(%{"cli_path" => missing})

    failing = script(directory, "failing-cli", "echo broken >&2\nexit 3")

    assert {:ok, %ProviderStatus{installed: true, compatible: false, smoke_ready: false, error: {:exit_status, 3}}} =
             Gemini.status(%{cli_path: failing})

    without_mode = script(directory, "old-pi", ~s(echo "pi 0.1"))

    assert {:ok, %ProviderStatus{installed: true, compatible: false, error: {:incompatible_cli, "--mode"}}} =
             Pi.status(%{cli_path: without_mode})
  end

  test "install previews return the exact package or script recipe" do
    for {adapter, {provider, argv}} <- @npm_recipes do
      assert {:ok, %{provider: ^provider, status: :dry_run, recipe: %{executable: "npm", argv: ^argv}}} =
               adapter.install(%{}, dry_run: true),
             inspect(adapter)
    end

    for {adapter, {provider, url}} <- @script_recipes do
      assert {:ok, %{provider: ^provider, status: :dry_run, recipe: %{source: ^url, steps: [download, run]}}} =
               adapter.install(%{}, dry_run: true)

      assert %{executable: "curl", argv: download_argv} = download
      assert url in download_argv and "=https" in download_argv
      assert run == %{executable: "bash", argv: ["<temporary-file>"]}
    end
  end

  test "Z.AI treats configured credentials as authenticated", %{directory: directory} do
    cli = script(directory, "claude", ~s(echo "claude 2.0"))

    for config <- [
          %{cli_path: cli, api_key: "configured"},
          %{"env" => %{"ZAI_API_KEY" => "configured"}, cli_path: cli},
          %{cli_path: cli, env: %{ANTHROPIC_AUTH_TOKEN: "configured"}}
        ] do
      assert {:ok, %ProviderStatus{authenticated: true, smoke_ready: true}} = Zai.status(config)
    end
  end

  test "Z.AI resolves the managed environment from request, options and configuration" do
    request = RunRequest.new!(prompt: "review", env: %{"API_TIMEOUT_MS" => "1500"}, env_mode: :replace)

    assert {:ok, env} =
             Zai.resolve_env(request, %{"api_key" => "config-key", :env => %{"CUSTOM" => "kept"}}, %{
               base_url: "https://proxy.example"
             })

    assert env["ANTHROPIC_BASE_URL"] == "https://proxy.example"
    assert env["API_TIMEOUT_MS"] == "1500"
    assert env["ANTHROPIC_AUTH_TOKEN"] == "config-key"
    assert env["CUSTOM"] == "kept"
    assert %{"ZAI_API_KEY" => nil, "ANTHROPIC_API_KEY" => nil, "CLAUDE_AGENT_OAUTH_TOKEN" => nil} = env

    unattended = RunRequest.new!(prompt: "review", env_mode: :replace, runtime_timeout_ms: 2_000)
    assert {:ok, env} = Zai.resolve_env(unattended, %{env: :invalid}, %{api_timeout_ms: 42})
    assert env["API_TIMEOUT_MS"] == "42"
    assert env["ANTHROPIC_AUTH_TOKEN"] == nil
    assert env["ANTHROPIC_BASE_URL"] =~ "z.ai"

    assert {:ok, %{"API_TIMEOUT_MS" => "2000"}} = Zai.resolve_env(unattended, %{}, %{})

    invalid = [
      {%{base_url: " "}, %{}, "Z.AI base_url must be a non-empty string"},
      {%{base_url: 1}, %{}, "Z.AI base_url must be a non-empty string"},
      {%{api_timeout_ms: "soon"}, %{}, "Z.AI api_timeout_ms must be :infinity or a positive integer"},
      {%{api_timeout_ms: 0}, %{}, "Z.AI api_timeout_ms must be :infinity or a positive integer"},
      {%{}, %{api_key: ""}, "Z.AI API key must be a non-empty string"}
    ]

    for {options, config, message} <- invalid do
      assert {:error, %Error{category: :validation, provider: :zai, message: ^message}} =
               Zai.resolve_env(unattended, config, options)
    end
  end

  test "Kimi requires a model and API key together" do
    request = RunRequest.new!(prompt: "x", env_mode: :replace, reasoning_effort: :high)

    assert {:ok, %{env: env}} =
             Kimi.prepare_request(request, %{env: [{"KIMI_MODEL_API_KEY", "key"}, {"KIMI_MODEL_NAME", "k2"}]})

    assert %{"KIMI_MODEL_NAME" => "k2", "KIMI_MODEL_API_KEY" => "key", "KIMI_MODEL_THINKING_EFFORT" => "high"} = env
    assert env["KIMI_CODE_NO_AUTO_UPDATE"] == "1"

    assert {:error, %Error{message: "KIMI_MODEL_API_KEY requires a model or KIMI_MODEL_NAME"}} =
             Kimi.prepare_request(request, %{"env" => %{"KIMI_MODEL_API_KEY" => "key"}})

    assert {:error, %Error{message: "KIMI_MODEL_NAME requires KIMI_MODEL_API_KEY"}} =
             Kimi.prepare_request(%{request | env: %{"KIMI_MODEL_NAME" => "k2"}}, %{env: :invalid})

    assert {:ok, %{"KIMI_DISABLE_CRON" => "1"} = env} = Kimi.acp_env(request, %{})
    refute Map.has_key?(env, "KIMI_MODEL_NAME")
  end

  defp script(directory, name, body) do
    path = Path.join(directory, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end
end
