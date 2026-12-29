defmodule Jido.Harness.SessionManagerTest do
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers
  alias Jido.Harness.Adapter.Message
  alias Jido.Harness.Session
  alias Jido.Harness.Signal

  setup context do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-session-test-#{System.unique_integer([:positive])}")
    configure_test_provider(Map.put(context, :journal_dir, journal_dir))
    :ok
  end

  test "runs multiple turns, carries provider identity, and supports replay" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, %{state: :idle, session_id: ^session_id}} = await_idle(session_id)

    assert {:ok, first_turn} = Session.send_message(session_id, "first")
    assert {:ok, first} = Session.await(session_id, first_turn, 5_000)
    assert first.status == :completed
    assert first.text == "fixture-ok"
    assert first.provider_session_id == "acp-fixture-session"

    assert {:ok, %{state: :idle, provider_session_id: "acp-fixture-session"}} =
             Session.info(session_id)

    assert {:ok, second_turn} = Session.send_message(session_id, "second")
    assert {:ok, second} = Session.await(session_id, second_turn, 5_000)
    assert second.provider_session_id == "acp-fixture-session"

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
    assert Signal.kind(hd(signals)) == :session_started
    assert Enum.any?(signals, &(Signal.kind(&1) == :session_ready))
    assert Enum.count(signals, &(Signal.kind(&1) == :turn_completed)) == 2
    assert Enum.map(signals, &Signal.sequence/1) == Enum.to_list(1..length(signals))
    assert Enum.all?(signals, &(&1.data["session_id"] == session_id and is_nil(&1.data["run_id"])))

    assert :ok = Session.close(session_id)
    assert {:ok, %{state: :closed}} = Session.info(session_id)
    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
    assert Enum.count(signals, &Signal.session_terminal?/1) == 1
    assert Signal.kind(List.last(signals)) == :session_closed
  end

  test "rejects concurrent sends and queues managed follow ups FIFO" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)
    assert {:ok, active} = Session.send_message(session_id, "slow")
    assert {:error, :busy} = Session.send_message(session_id, "not accepted")
    assert {:ok, queued_one} = Session.follow_up(session_id, "one")
    assert {:ok, queued_two} = Session.follow_up(session_id, "two")

    assert {:ok, %{status: :completed}} = Session.await(session_id, active, 5_000)
    assert {:ok, %{status: :completed}} = Session.await(session_id, queued_one, 5_000)
    assert {:ok, %{status: :completed}} = Session.await(session_id, queued_two, 5_000)

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)

    completed =
      signals
      |> Enum.filter(&(Signal.kind(&1) == :turn_completed))
      |> Enum.map(& &1.data["turn_id"])

    assert completed == [active, queued_one, queued_two]
  end

  test "interrupts a turn without closing the session and await timeout is non-destructive" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "wait")
    assert {:error, :timeout} = Session.await(session_id, turn_id, 10)
    assert {:ok, %{state: :running}} = Session.info(session_id)

    [{worker, _value}] = Registry.lookup(Jido.Harness.SessionRegistry, session_id)
    assert eventually(fn -> :sys.get_state(worker).waiters == %{} end)

    assert :ok = Session.interrupt(session_id)
    assert {:ok, %{status: :interrupted}} = Session.await(session_id, turn_id, 5_000)
    assert {:ok, %{state: :idle}} = Session.info(session_id)
    assert {:ok, _turn_id} = Session.send_message(session_id, "wait")
    assert {:error, %Jido.Harness.Error{details: %{capability: :steer}}} = Session.steer(session_id, "x")
  end

  test "survives its opening caller and enforces idle timeout" do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {:opened, Session.start(:test, %{session_idle_timeout_ms: 50})})
      end)

    assert_receive {:opened, {:ok, session_id}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 1_000
    assert eventually(fn -> match?({:ok, %{state: :closed}}, Session.info(session_id)) end)
  end

  test "configures managed future turns and prunes terminal sessions" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)
    assert :ok = Session.configure(session_id, %{"model" => "fixture-model"})
    assert :ok = Session.close(session_id)
    assert :ok = Session.prune(session_id)
    assert {:error, :not_found} = Session.info(session_id)
  end

  test "accepts Codex xhigh sessions and rejects unsupported providers" do
    assert {:ok, session_id} =
             Session.start(:codex, %{reasoning_effort: :xhigh})

    assert {:ok, %{state: :idle}} = await_idle(session_id)
    assert :ok = Session.configure(session_id, %{reasoning_effort: :xhigh})
    assert :ok = Session.close(session_id)
    assert :ok = Session.prune(session_id)

    assert {:error,
            %Jido.Harness.Error{
              provider: :claude,
              details: %{field: :reasoning_effort}
            }} = Session.start(:claude, %{reasoning_effort: :xhigh})
  end

  @tag requirement: "unsupported turn input is rejected before provider dispatch"
  test "rejects unsupported rich turn inputs before provider dispatch" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)

    assert {:error, %Jido.Harness.Error{details: %{capability: :structured_output}}} =
             Session.send_message(session_id, %{prompt: "hello", output_schema: %{"type" => "string"}})

    assert {:error, %Jido.Harness.Error{details: %{capability: :multimodal}}} =
             Session.send_message(session_id, %{
               content: [%{"type" => "image", "url" => "https://example.invalid/image.png"}]
             })

    assert {:error, %Jido.Harness.Error{message: "unknown turn provider option"}} =
             Session.send_message(session_id, %{prompt: "hello", provider_options: %{unknown: true}})

    assert {:ok, %{state: :idle}} = Session.info(session_id)

    # Decoded JSON gives string keys; a plain text block is not multimodal input.
    assert {:ok, turn_id} = Session.send_message(session_id, %{content: [%{"type" => "text", "text" => "hello"}]})
    assert {:ok, %{status: :completed}} = Session.await(session_id, turn_id, 5_000)
  end

  test "drops late events after a turn terminal" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "hello")
    assert {:ok, %{status: :completed}} = Session.await(session_id, turn_id, 5_000)

    [{worker, _value}] = Registry.lookup(Jido.Harness.SessionRegistry, session_id)

    send(
      worker,
      {:session_adapter_message,
       Message.new!(
         type: :turn_completed,
         turn_id: turn_id,
         payload: %{"duplicate" => true}
       )}
    )

    Process.sleep(10)
    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)

    assert Enum.count(signals, fn signal ->
             Signal.kind(signal) == :turn_completed and signal.data["turn_id"] == turn_id
           end) == 1
  end

  test "closing an active session terminates active and queued turns without idle churn" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)
    assert {:ok, active_id} = Session.send_message(session_id, "wait")
    assert {:ok, queued_id} = Session.follow_up(session_id, "never starts")
    assert :ok = Session.close(session_id)

    assert {:ok, %{status: :interrupted}} = Session.await(session_id, active_id, 2_000)
    assert {:ok, %{status: :interrupted}} = Session.await(session_id, queued_id, 2_000)
    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)

    first_interrupted = Enum.find_index(signals, &(Signal.kind(&1) == :turn_interrupted))
    assert first_interrupted
    refute signals |> Enum.drop(first_interrupted) |> Enum.any?(&(Signal.kind(&1) == :session_idle))
    assert Signal.kind(List.last(signals)) == :session_closed
  end

  test "a transport exit produces a retained failed session instead of crashing its worker" do
    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)
    [{worker, _value}] = Registry.lookup(Jido.Harness.SessionRegistry, session_id)
    handle = :sys.get_state(worker).handle
    Process.exit(handle, :kill)

    assert match?({:error, _reason}, Session.send_message(session_id, "after exit"))
    assert eventually(fn -> match?({:ok, %{state: :failed}}, Session.info(session_id)) end)
    assert Process.alive?(worker)

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
    assert Enum.count(signals, &Signal.session_terminal?/1) == 1
    assert Signal.kind(List.last(signals)) == :session_failed
  end

  test "a session that exits while it is being read is reported as not found" do
    session_id = "session_exiting_#{System.unique_integer([:positive])}"
    test_pid = self()

    worker =
      spawn(fn ->
        {:ok, _owner} = Registry.register(Jido.Harness.SessionRegistry, session_id, nil)
        send(test_pid, :registered)
        # Exit normally on the first call, as a pruned worker does.
        receive do: ({:"$gen_call", _from, _message} -> :ok)
      end)

    assert_receive :registered
    monitor = Process.monitor(worker)
    assert {:error, :not_found} = Session.info(session_id)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
  end

  test "rejects the removed transport selection option" do
    Application.put_env(:jido_harness, :providers, %{codex: Jido.Harness.Adapters.Codex})
    Application.put_env(:jido_harness, :provider_config, %{codex: %{}})

    assert {:error,
            %Jido.Harness.Error{
              message: "unknown session request option",
              details: %{key: :transport}
            }} =
             Session.start(:codex, %{
               transport: :app_server
             })
  end

  test "validates malformed session and turn option lists without raising" do
    assert {:error, %Jido.Harness.Error{message: "options must be a keyword list"}} =
             Session.start(:test, %{}, [:invalid])

    assert {:ok, session_id} = Session.start(:test)
    assert {:ok, _info} = await_idle(session_id)

    assert {:error, %Jido.Harness.Error{message: "options must be a keyword list"}} =
             Session.send_message(session_id, "hello", [:invalid])

    assert {:error, %Jido.Harness.Error{message: "await timeout must be :infinity or a non-negative integer"}} =
             Session.await(session_id, "missing", "later")
  end

  defp await_idle(session_id, attempts \\ 100)

  defp await_idle(_session_id, 0), do: {:error, :timeout}

  defp await_idle(session_id, attempts) do
    case Session.info(session_id) do
      {:ok, %{state: :idle}} = result ->
        result

      _ ->
        Process.sleep(10)
        await_idle(session_id, attempts - 1)
    end
  end

  defp eventually(function, attempts \\ 100)
  defp eventually(_function, 0), do: false

  defp eventually(function, attempts) do
    if function.() do
      true
    else
      Process.sleep(10)
      eventually(function, attempts - 1)
    end
  end
end
