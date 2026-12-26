defmodule Jido.Harness.Adapters.AntigravityNative do
  @moduledoc """
  Antigravity provider profile that starts `agy acp --stdio` and uses the CLI's
  existing sign-in. The ACP server supplies the model choices for each session.
  """
  @behaviour Jido.Harness.Adapter

  alias Jido.Harness.{ACPAgentSpec, AdapterSpec, Adapters.Helpers, Capabilities}

  @install_url "https://antigravity.google/cli/install.sh"

  @impl true
  def spec do
    %AdapterSpec{
      provider: :antigravity_native,
      name: "Antigravity CLI (native ACP)",
      executable: "agy",
      docs_url: "https://antigravity.google/docs/ide/extensions/acp/",
      capabilities: %Capabilities{
        streaming?: true,
        tool_calls?: true,
        tool_results?: true,
        thinking?: true,
        resume?: true,
        usage?: true,
        native_cancel?: true
      },
      acp_agent:
        ACPAgentSpec.native("agy", ["acp", "--stdio"], %{
          maturity: :experimental,
          capabilities: %{
            load_session: true,
            multimodal: true,
            dynamic_model: true,
            dynamic_configuration: true,
            usage: true
          },
          turn_options: [:attachments, :content],
          configuration_options: [:model, :reasoning_effort]
        }),
      normalized_options: [:model, :provider_session_id, :mcp_config, :attachments, :reasoning_effort],
      normalized_values: %{reasoning_effort: [nil, :low, :medium, :high, :xhigh]},
      install: %{script: @install_url}
    }
  end

  @impl true
  def status(config) do
    Helpers.status(:antigravity_native, spec().executable, [], config,
      capabilities: spec().capabilities,
      compatibility_argv: ["acp", "--help"],
      compatibility_pattern: "Usage: agy acp"
    )
  end

  @impl true
  def acp_configuration(changes) do
    case Map.pop(changes, :reasoning_effort) do
      {nil, changes} -> changes
      {effort, changes} -> Map.put(changes, :thought_level, effort)
    end
  end

  @impl true
  def install(_config, options), do: Helpers.install_script(:antigravity_native, @install_url, options)
end
