defmodule Jido.Harness do
  @moduledoc """
  Normalized, supervised runtime for coding-agent CLIs.

  Jido.Harness runs coding-agent CLIs through one ACP interface and translates
  ACP activity into validated Elixir requests, ordered native Signals, terminal
  results, readiness information, capabilities, and errors. Built-in adapters
  cover Amp, Antigravity CLI (native and wrapper, experimental), Claude Code, Codex, Cursor CLI,
  Gemini CLI, Grok, Kimi Code, Oh My Pi (experimental), OpenCode, Pi, and Z.AI.

  `run/3` is the simplest entry point. It starts one supervised finite run,
  waits for completion, and returns a `Jido.Harness.RunResult`.

      {:ok, %Jido.Harness.RunResult{status: :completed} = result} =
        Jido.Harness.run(:codex, "Reply with exactly: ready",
          cwd: File.cwd!(),
          runtime_timeout_ms: 300_000,
          await_timeout: 320_000
        )

  Use the lifecycle modules for explicit resource control:

  * `Jido.Harness.Run` manages detached finite runs.
  * `Jido.Harness.Session` owns multi-turn conversations.
  * `Jido.Harness.Process` manages structured executable-and-argv processes.
  * `Jido.Harness.Amp` controls Amp threads that run in remote Orbs.

  These resources belong to the application supervision tree rather than the
  caller that starts, streams, or awaits them. Stable harness IDs are distinct
  from provider-owned resume identifiers.

  Shared provider semantics have stable normalized fields. Optional behavior is
  declared through capability structs, and provider-specific escape hatches are
  explicit. See the [overview](overview.html) and
  [normalization guide](normalization_and_data_model.html).
  """

  require Logger

  alias Jido.Harness.Adapters.Helpers
  alias Jido.Harness.{AdapterSpec, Error, ProviderStatus, Registry, Run, RunRequest, RunResult, Validation}

  @version "3.0.0-rc.1"

  @type provider :: atom()
  @type request :: String.t() | map() | keyword() | RunRequest.t()
  @type result(value) :: {:ok, value} | {:error, term()}

  @doc "Returns the package version."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  Returns all built-in and configured adapter specs, ordered by provider name.

  A configured provider whose adapter spec fails validation is left out and
  logged as a warning; `status/1` and `install/2` return its error.
  """
  @spec providers() :: [AdapterSpec.t()]
  def providers do
    Registry.providers()
    |> Map.keys()
    |> Enum.sort()
    |> Enum.flat_map(fn provider ->
      case Registry.spec(provider) do
        {:ok, spec} ->
          [spec]

        {:error, error} ->
          Logger.warning("Jido.Harness omits provider #{inspect(provider)}: #{Exception.message(error)}")
          []
      end
    end)
  end

  @doc "Returns the configured default provider, if one is set."
  @spec default_provider() :: provider() | nil
  def default_provider, do: Registry.default_provider()

  @doc """
  Runs a request to completion using its provider or the configured default.

  The request may be a prompt, a map, a keyword list, or a
  `Jido.Harness.RunRequest`. Pass `:await_timeout` to bound only the caller's
  wait; a wait timeout does not cancel the supervised run.
  """
  @spec run(request()) :: result(RunResult.t())
  def run(request), do: run(request, [])

  @doc """
  Runs a request to completion with an explicit provider.

  This two-argument form also accepts a providerless request followed by its
  options. An atom in the first position is always treated as a provider.
  """
  @spec run(provider() | request(), request() | keyword()) :: result(RunResult.t())
  def run(provider, request) when is_atom(provider), do: run(provider, request, [])
  def run(request, options), do: execute(fn run_options -> Run.start(request, run_options) end, options)

  @doc "Runs a request to completion with an explicit provider and options."
  @spec run(provider(), request(), keyword()) :: result(RunResult.t())
  def run(provider, request, options) do
    execute(fn run_options -> Run.start(provider, request, run_options) end, options)
  end

  @doc "Returns normalized installation, compatibility, authentication, and ACP session status."
  @spec status(provider()) :: result(ProviderStatus.t())
  def status(provider) do
    with {:ok, adapter} <- Registry.lookup(provider),
         {:ok, spec} <- Registry.spec(provider),
         config = Registry.provider_config(provider),
         {:ok, status} <- adapter_status(provider, adapter, config) do
      acp_agent = spec.acp_agent
      acp_path = config[:acp_path] || config["acp_path"] || (acp_agent && acp_agent.executable)

      session_ready =
        status.session_ready != false and not is_nil(acp_agent) and executable_available?(acp_path)

      {:ok, %{status | acp_agent: acp_agent, session_ready: session_ready}}
    end
  end

  defp adapter_status(provider, adapter, config) do
    case adapter.status(config) do
      {:ok, %ProviderStatus{}} = ok ->
        ok

      {:error, %Error{}} = error ->
        error

      other ->
        reason = with {:error, reason} <- other, do: reason

        {:error,
         Error.new(:provider, "provider status check failed: #{inspect(reason, limit: 10, printable_limit: 500)}",
           provider: provider,
           cause: reason
         )}
    end
  end

  @doc """
  Performs or previews the provider CLI and required ACP adapter installation recipes.

  Pass `dry_run: true` to return the recipe without running it. Every provider
  returns `%{provider: provider, status: status, components: %{cli: cli, acp: acp}}`.
  `acp` is `nil` when the CLI has a native ACP mode. `status` is the shared
  status of the steps, `:dry_run` or `:installed`.

  If the CLI step succeeds and the ACP adapter step fails, the error's
  `details.completed` holds the CLI result, so callers can tell that the CLI
  is already installed.
  """
  @spec install(provider(), keyword()) :: result(term())
  def install(provider, options \\ []) do
    with {:ok, adapter} <- Registry.lookup(provider),
         {:ok, spec} <- Registry.spec(provider),
         {:ok, cli_result} <- install_cli(provider, adapter, options),
         {:ok, acp_result} <- install_acp_step(provider, spec.acp_agent, options, cli_result) do
      {:ok, %{provider: provider, status: cli_result.status, components: %{cli: cli_result, acp: acp_result}}}
    end
  end

  defp install_acp_step(provider, acp_agent, options, cli_result) do
    case install_acp_agent(provider, acp_agent, options) do
      {:ok, _result} = ok ->
        ok

      {:error, %Error{} = error} ->
        {:error, %{error | details: Map.put(error.details, :completed, %{cli: cli_result})}}

      {:error, reason} ->
        {:error,
         Error.new(:provider, "ACP adapter installation failed",
           provider: provider,
           cause: reason,
           details: %{completed: %{cli: cli_result}}
         )}
    end
  end

  defp install_cli(provider, adapter, options) do
    if function_exported?(adapter, :install, 2) do
      adapter.install(Registry.provider_config(provider), options)
    else
      {:error, Error.new(:provider, "provider does not expose an installation recipe", provider: provider)}
    end
  end

  defp install_acp_agent(_provider, %Jido.Harness.ACPAgentSpec{source: :native}, _options), do: {:ok, nil}

  defp install_acp_agent(provider, %Jido.Harness.ACPAgentSpec{source: :adapter, package: package}, options),
    do: Helpers.install_npm(provider, package, options)

  defp install_acp_agent(_provider, nil, _options), do: {:ok, nil}

  defp execute(start_run, options) do
    with {:ok, options} <- Validation.keyword_options(options),
         await_timeout = Keyword.get(options, :await_timeout, :infinity),
         :ok <- Validation.await_timeout(await_timeout),
         {:ok, run_id} <- start_run.(Keyword.delete(options, :await_timeout)) do
      Run.await(run_id, await_timeout)
    end
  end

  defp executable_available?(path) when is_binary(path) do
    (Path.type(path) == :absolute and File.regular?(path)) or not is_nil(System.find_executable(path))
  end

  defp executable_available?(_path), do: false
end
