defmodule Jido.Harness.AdapterTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.{ACPAgentSpec, Error, Registry, RequestResolver}
  alias Jido.Harness.Adapters.Omp

  @profiles %{
    amp: {"amp-acp", :adapter, "amp-acp@0.9.0", []},
    antigravity: {"refined-antigravity-acp", :adapter, "@simonepri/refined-antigravity-acp@1.6.3", []},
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
end
