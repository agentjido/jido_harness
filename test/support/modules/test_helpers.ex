defmodule Jido.Harness.TestHelpers do
  @moduledoc false

  alias Jido.Harness.ProcessInfo
  alias Jido.Harness.Run
  alias Jido.Harness.RunInfo
  alias Jido.Harness.Session
  alias Jido.Harness.SessionInfo

  @fixtures_dir Path.expand("../fixtures", __DIR__)

  def fixture_path(name), do: Path.join(@fixtures_dir, name)

  # Providers whose ACP agent is the fake ACP fixture in every test.
  @fixture_providers [
    :amp,
    :antigravity,
    :antigravity_native,
    :claude,
    :codex,
    :cursor,
    :gemini,
    :grok,
    :kimi,
    :limited,
    :omp,
    :opencode,
    :owned_cli,
    :pi,
    :zai
  ]

  @doc """
  Installs the provider configuration that every test shares, once per suite.

  Tests never change it, so modules that rely on it can run concurrently.
  Each test closes or cancels what it starts; whatever remains is cleaned up
  after the suite.
  """
  def configure_suite do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-test-#{System.unique_integer([:positive])}")
    acp_fixture = fixture_path("fake_acp_cli.py")

    Application.put_env(:jido_harness, :providers, %{
      test: Jido.Harness.TestAdapter,
      owned_cli: Jido.Harness.OwnedCLITestAdapter,
      limited: Jido.Harness.LimitedTestAdapter,
      missing_acp: Jido.Harness.MissingACPTestAdapter,
      small_tail: Jido.Harness.SmallTailTestAdapter
    })

    Application.put_env(
      :jido_harness,
      :provider_config,
      @fixture_providers
      |> Map.new(&{&1, %{acp_path: acp_fixture}})
      |> Map.put(:test, %{acp_path: acp_fixture, retention: %{journal_dir: journal_dir}})
      |> Map.put(:missing_acp, %{acp_path: "missing-acp-fixture"})
      |> Map.put(:small_tail, %{acp_path: acp_fixture, retention: %{journal_dir: journal_dir, memory_bytes: 256}})
    )

    Application.put_env(:jido_harness, :process_manager, %{journal_dir: journal_dir})

    ExUnit.after_suite(fn _result ->
      cleanup_all()
      File.rm_rf!(journal_dir)
    end)

    :ok
  end

  @doc """
  Adds providers and their configuration to the suite configuration. Use keys
  no other test registers; they stay registered for the rest of the suite.
  """
  def register_providers(providers, config \\ %{}) do
    :global.trans({__MODULE__, :providers}, fn ->
      for {key, entries} <- [providers: providers, provider_config: config] do
        Application.put_env(:jido_harness, key, Map.merge(Application.get_env(:jido_harness, key, %{}), entries))
      end
    end)

    :ok
  end

  @doc """
  Restores the suite's provider and process configuration after the test.
  Only synchronous tests may change it.
  """
  def restore_suite_config(_context \\ %{}) do
    saved =
      for key <- [:providers, :provider_config, :default_provider, :process_manager, :process_driver],
          do: {key, Application.fetch_env(:jido_harness, key)}

    ExUnit.Callbacks.on_exit(fn -> Enum.each(saved, &restore_env/1) end)
    :ok
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:jido_harness, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:jido_harness, key)

  @doc """
  Returns the ACP transport whose context satisfies `match?`. Other tests'
  transports may exit while the supervisor's children are inspected.
  """
  def find_transport(match?) do
    Jido.Harness.SessionTransportSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.find_value(fn {_id, pid, _type, _modules} ->
      try do
        if match?.(:sys.get_state(pid).context), do: pid
      catch
        :exit, _reason -> nil
      end
    end)
  end

  @doc "Waits, without polling, until an OS process exits; returns false on timeout."
  def os_process_exits?(os_pid, timeout_ms \\ 5_000) do
    arguments = [fixture_path("await_exit.py"), Integer.to_string(os_pid), Float.to_string(timeout_ms / 1_000)]
    {_output, status} = System.cmd("python3", arguments, stderr_to_stdout: true)
    status == 0
  end

  @doc "Removes every run, session, and process. Only synchronous tests may call it."
  def cleanup_all(_context \\ %{}) do
    cleanup_sessions()
    cleanup_runs()
    cleanup_transports()
    cleanup_processes()
  end

  @doc """
  Forwards every session, run, and process Signal to the calling test as
  `{:harness_signal, id, kind}`, so the test can wait for one with
  `assert_receive` instead of polling. Subscribe before starting the resource.
  Signals of other tests' resources arrive too; match on the ID.
  """
  def subscribe_signals(_context \\ %{}) do
    handler = {__MODULE__, make_ref()}

    process_events =
      for type <- [:started, :stdout, :stderr, :exited, :failed, :cancelled, :timed_out],
          do: [:jido, :harness, :process, type]

    :telemetry.attach_many(
      handler,
      [[:jido, :harness, :session, :signal], [:jido, :harness, :run, :signal] | process_events],
      &__MODULE__.forward_signal/4,
      self()
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  @doc false
  def forward_signal([:jido, :harness, :process, type], _measurements, metadata, test),
    do: send(test, {:harness_signal, metadata.process_id, :"process_#{type}"})

  def forward_signal(_event, _measurements, metadata, test) do
    id = metadata[:session_id] || metadata[:run_id]
    send(test, {:harness_signal, id, Jido.Harness.Signal.kind(%Jido.Signal{id: "", source: "", type: metadata.type})})
  end

  @doc """
  Waits for a subscribed process start whose info satisfies `match?` and
  returns its process ID.
  """
  def await_process(match?, timeout \\ 5_000) do
    receive do
      {:harness_signal, id, :process_started} ->
        case Jido.Harness.Process.info(id) do
          {:ok, info} -> if match?.(info), do: id, else: await_process(match?, timeout)
          _error -> await_process(match?, timeout)
        end
    after
      timeout -> ExUnit.Assertions.flunk("no matching process started within #{timeout} ms")
    end
  end

  @doc """
  Waits until the state of a `GenServer` satisfies `predicate`, without polling:
  a debug hook reports each state the server enters. Returns that state.
  """
  def await_server_state(server, predicate, timeout \\ 5_000) do
    test = self()
    ref = make_ref()

    hook = fn
      hook_state, event, _name ->
        case event do
          {:noreply, state} -> report_state(test, ref, predicate, state, hook_state)
          {:out, _reply, _to, state} -> report_state(test, ref, predicate, state, hook_state)
          _event -> hook_state
        end
    end

    :ok = :sys.install(server, {hook, :waiting})
    current = :sys.get_state(server)
    if predicate.(current), do: send(test, {ref, :reached, current})

    receive do
      {^ref, :reached, state} ->
        _ = :sys.remove(server, hook)
        state
    after
      timeout ->
        _ = :sys.remove(server, hook)
        ExUnit.Assertions.flunk("server state did not match within #{timeout} ms")
    end
  end

  defp report_state(test, ref, predicate, state, hook_state) do
    if predicate.(state) do
      send(test, {ref, :reached, state})
      :done
    else
      hook_state
    end
  end

  defp cleanup_runs do
    Enum.each(Run.list(), fn info ->
      unless RunInfo.terminal?(info), do: Run.cancel(info.run_id)
      Run.prune(info.run_id)
    end)
  end

  defp cleanup_sessions do
    Enum.each(Session.list(), fn info ->
      unless SessionInfo.terminal?(info), do: Session.close(info.session_id)
      Session.prune(info.session_id)
    end)
  end

  # Tests that open an ACP adapter without a session own its transport.
  # Stopping it first keeps it from crashing when its process is killed.
  defp cleanup_transports do
    for {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(Jido.Harness.SessionTransportSupervisor),
        is_pid(pid),
        do: DynamicSupervisor.terminate_child(Jido.Harness.SessionTransportSupervisor, pid)
  end

  defp cleanup_processes do
    Enum.each(Jido.Harness.Process.list(), fn info ->
      unless ProcessInfo.terminal?(info), do: Jido.Harness.Process.kill(info.process_id)
      _ = Jido.Harness.Process.await(info.process_id, 2_000)
      Jido.Harness.Process.prune(info.process_id)
    end)
  end
end
