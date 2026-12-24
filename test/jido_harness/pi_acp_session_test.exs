defmodule Jido.Harness.PiACPSessionTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.Session
  alias Jido.Harness.TestHelpers

  setup do
    providers = Application.get_env(:jido_harness, :providers)
    config = Application.get_env(:jido_harness, :provider_config)
    fixture = TestHelpers.fixture_path("fake_acp_cli.py")
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-pi-#{System.unique_integer([:positive])}")

    Application.put_env(:jido_harness, :providers, %{pi: Jido.Harness.Adapters.Pi})

    Application.put_env(:jido_harness, :provider_config, %{
      pi: %{acp_path: fixture, retention: %{journal_dir: journal_dir}}
    })

    on_exit(fn ->
      TestHelpers.cleanup_sessions()
      TestHelpers.cleanup_processes()
      restore(:providers, providers)
      restore(:provider_config, config)
      File.rm_rf!(journal_dir)
    end)

    :ok
  end

  test "Pi uses the common ACP session and configuration path" do
    assert {:ok, session_id} = Session.start(:pi)
    assert {:ok, %{provider_session_id: "acp-fixture-session"}} = await_ready(session_id)

    assert :ok = Session.configure(session_id, %{reasoning_effort: :high})
    assert {:ok, first_id} = Session.send_message(session_id, "first")

    assert {:ok, %{status: :completed, text: "fixture-ok"}} =
             Session.await(session_id, first_id, 2_000)

    assert {:ok, held_id} = Session.send_message(session_id, "wait")

    assert {:error, %Jido.Harness.Error{details: %{capability: :steer}}} =
             Session.steer(session_id, "finish")

    assert :ok = Session.interrupt(session_id, held_id)
    assert {:ok, %{status: :interrupted}} = Session.await(session_id, held_id, 2_000)
  end

  test "Pi declares unsupported ACP features before process dispatch" do
    assert {:error, %Jido.Harness.Error{message: "ACP agent does not support MCP servers"}} =
             Session.start(:pi, %{mcp_config: %{test: %{command: "test"}}})
  end

  defp await_ready(session_id, attempts \\ 100)
  defp await_ready(_session_id, 0), do: {:error, :timeout}

  defp await_ready(session_id, attempts) do
    case Session.info(session_id) do
      {:ok, %{state: :idle, provider_session_id: id}} = result when is_binary(id) ->
        result

      _ ->
        Process.sleep(10)
        await_ready(session_id, attempts - 1)
    end
  end

  defp restore(key, nil), do: Application.delete_env(:jido_harness, key)
  defp restore(key, value), do: Application.put_env(:jido_harness, key, value)
end
