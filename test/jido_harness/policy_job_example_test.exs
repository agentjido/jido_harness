Code.require_file("../../guides/recipes/policy_job.exs", __DIR__)

defmodule Jido.Harness.PolicyJobExampleTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.Examples.PolicyJob
  alias Jido.Harness.ProcessInfo
  alias Jido.Harness.Session
  alias Jido.Harness.SessionInfo
  alias Jido.Harness.{Signal, SignalFactory}
  import Jido.Harness.TestHelpers

  setup context do
    journal_dir = Path.join(System.tmp_dir!(), "harness-policy-#{System.unique_integer([:positive])}")
    configure_test_provider(Map.put(context, :journal_dir, journal_dir))
    :ok
  end

  test "a bounded job uses host policy and closes its session and process" do
    caller = self()

    policy = fn event ->
      send(caller, {:policy_request, event})
      :approve
    end

    assert {:ok, %{status: :completed, text: "approved"}} = PolicyJob.run(:test, "approval", policy)
    assert_receive {:policy_request, %Jido.Signal{} = request}
    assert Signal.kind(request) == :approval_requested
    request_id = request.data["request_id"]
    assert String.starts_with?(request_id, "request_")
    assert_closed()
  end

  test "policy errors, invalid answers, and timeouts deny access" do
    for policy <- [
          fn _ -> raise "policy failed" end,
          fn _ -> :invalid end,
          fn _ ->
            Process.sleep(1_000)
            :approve
          end
        ] do
      assert {:ok, %{status: :completed, text: "denied"}} =
               PolicyJob.run(:test, "approval", policy, policy_timeout_ms: 50)
    end

    assert_closed()
  end

  test "OpenCode policy jobs do not require a provider approval-mode option" do
    fixture = fixture_path("fake_acp_cli.py")

    for {decision, text} <- [approve: "approved", deny: "denied"] do
      assert {:ok, %{status: :completed, text: ^text} = result} =
               PolicyJob.run(:opencode, "request approval", fn _ -> decision end, session_options: %{acp_path: fixture})

      approval = Enum.find(result.signals, &(Signal.kind(&1) == :approval_requested))
      assert SignalFactory.payload(approval)["tool_call"]["toolCallId"] == "tool-1"
      assert String.starts_with?(approval.data["request_id"], "request_")
    end

    assert_closed()
  end

  test "a job deadline closes its session even when the provider waits" do
    result = PolicyJob.run(:test, "wait", fn _ -> :deny end, timeout_ms: 50)
    assert match?({:error, :timeout}, result) or match?({:ok, %{status: :failed}}, result)
    assert_closed()
  end

  defp assert_closed do
    assert Enum.all?(Session.list(), &SessionInfo.terminal?/1)

    Enum.each(Jido.Harness.Process.list(), fn info ->
      assert {:ok, final} = Jido.Harness.Process.await(info.process_id, 2_000)
      assert ProcessInfo.terminal?(final)
    end)
  end
end
