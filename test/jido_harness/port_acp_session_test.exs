defmodule Jido.Harness.PortACPSessionTest do
  # An ACP session whose agent runs through the port driver, the one Windows
  # uses. On Windows the agent is started through a .cmd file, as the
  # commands npm installs there are.
  use ExUnit.Case, async: false

  alias Jido.Harness.Session
  alias Jido.Harness.TestHelpers

  setup {TestHelpers, :subscribe_signals}

  setup do
    providers = Application.get_env(:jido_harness, :providers)
    config = Application.get_env(:jido_harness, :provider_config)
    driver = Application.get_env(:jido_harness, :process_driver)
    dir = Path.join(System.tmp_dir!(), "jido-harness-port-acp-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    Application.put_env(:jido_harness, :process_driver, Jido.Harness.ProcessDriver.Port)
    Application.put_env(:jido_harness, :providers, %{kimi: Jido.Harness.Adapters.Kimi})

    Application.put_env(:jido_harness, :provider_config, %{
      kimi: %{acp_path: agent(dir), retention: %{journal_dir: Path.join(dir, "journal")}}
    })

    on_exit(fn ->
      TestHelpers.cleanup_all()
      restore(:providers, providers)
      restore(:provider_config, config)
      restore(:process_driver, driver)
      File.rm_rf(dir)
    end)

    :ok
  end

  test "turns run, a long reply arrives whole, and closing ends the agent" do
    assert {:ok, session_id} = Session.start(:kimi, %{})
    assert {:ok, %{provider_session_id: "acp-fixture-session"}} = await_ready(session_id)

    assert {:ok, first} = Session.send_message(session_id, "first")
    assert {:ok, %{status: :completed, text: "fixture-ok"}} = Session.await(session_id, first, 15_000)

    assert {:ok, large} = Session.send_message(session_id, "large")
    assert {:ok, %{status: :completed, text: text}} = Session.await(session_id, large, 15_000)
    assert byte_size(text) == 10_000

    process =
      Enum.find(Jido.Harness.Process.list(), fn process ->
        process.metadata[:session_id] == session_id and process.metadata[:protocol] == :acp
      end)

    assert %{state: :running} = process
    assert :ok = Session.close(session_id)
    assert {:ok, %{state: state}} = Jido.Harness.Process.await(process.process_id, 20_000)
    assert state in [:exited, :cancelled, :failed]
  end

  defp agent(dir) do
    fixture = TestHelpers.fixture_path("fake_acp_cli.py")

    case :os.type() do
      {:win32, _name} ->
        python = System.find_executable("python") || System.find_executable("python3")
        path = Path.join(dir, "agent.cmd")
        File.write!(path, "@\"#{windows(python)}\" \"#{windows(fixture)}\" %*\r\n")
        path

      _other ->
        fixture
    end
  end

  defp windows(path), do: String.replace(path, "/", "\\")

  defp restore(key, nil), do: Application.delete_env(:jido_harness, key)
  defp restore(key, value), do: Application.put_env(:jido_harness, key, value)

  defp await_ready(session_id) do
    receive do
      {:harness_signal, ^session_id, :session_ready} ->
        :ok

      {:harness_signal, ^session_id, :session_failed} ->
        flunk("session failed while starting: #{inspect(Session.info(session_id))}")
    after
      15_000 -> flunk("session did not become ready")
    end

    assert {:ok, %{state: :idle}} = result = Session.info(session_id)
    result
  end
end
