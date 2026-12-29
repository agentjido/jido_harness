Code.require_file("../../guides/recipes/policy_job.exs", __DIR__)

defmodule Jido.Harness.PolicyJobExampleTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Examples.PolicyJob
  alias Jido.Harness.ProcessInfo
  alias Jido.Harness.Session
  alias Jido.Harness.SessionInfo
  alias Jido.Harness.{Signal, SignalFactory}
  import Jido.Harness.TestHelpers, only: [fixture_path: 1]

  # Other tests run sessions concurrently; this test's sessions carry its tag.
  setup do
    tag = %{"test" => inspect(make_ref())}
    %{tag: tag, session_options: %{metadata: tag}}
  end

  test "a bounded job uses host policy and closes its session and process", %{tag: tag, session_options: options} do
    caller = self()

    policy = fn event ->
      send(caller, {:policy_request, event})
      :approve
    end

    assert {:ok, %{status: :completed, text: "approved"}} =
             PolicyJob.run(:test, "approval", policy, session_options: options)

    assert_receive {:policy_request, %Jido.Signal{} = request}
    assert Signal.kind(request) == :approval_requested
    request_id = request.data["request_id"]
    assert String.starts_with?(request_id, "request_")
    assert_closed(tag)
  end

  test "policy errors, invalid answers, and timeouts deny access", %{tag: tag, session_options: options} do
    for policy <- [
          fn _ -> raise "policy failed" end,
          fn _ -> :invalid end,
          # Never answers
          fn _ -> receive(do: (:never -> :approve)) end
        ] do
      assert {:ok, %{status: :completed, text: "denied"}} =
               PolicyJob.run(:test, "approval", policy, policy_timeout_ms: 50, session_options: options)
    end

    assert_closed(tag)
  end

  test "OpenCode policy jobs do not require a provider approval-mode option", %{tag: tag} do
    fixture = fixture_path("fake_acp_cli.py")

    for {decision, text} <- [approve: "approved", deny: "denied"] do
      assert {:ok, %{status: :completed, text: ^text} = result} =
               PolicyJob.run(:opencode, "request approval", fn _ -> decision end,
                 session_options: %{acp_path: fixture, metadata: tag}
               )

      approval = Enum.find(result.signals, &(Signal.kind(&1) == :approval_requested))
      assert SignalFactory.payload(approval)["tool_call"]["toolCallId"] == "tool-1"
      assert String.starts_with?(approval.data["request_id"], "request_")
    end

    assert_closed(tag)
  end

  test "a job deadline closes its session even when the provider waits", %{tag: tag, session_options: options} do
    result = PolicyJob.run(:test, "wait", fn _ -> :deny end, timeout_ms: 50, session_options: options)
    assert match?({:error, :timeout}, result) or match?({:ok, %{status: :failed}}, result)
    assert_closed(tag)
  end

  defp assert_closed(tag) do
    sessions = Enum.filter(Session.list(), &(&1.metadata == tag))
    assert sessions != []
    assert Enum.all?(sessions, &SessionInfo.terminal?/1)
    ids = Enum.map(sessions, & &1.session_id)

    Jido.Harness.Process.list()
    |> Enum.filter(&(&1.metadata[:session_id] in ids))
    |> Enum.each(fn info ->
      assert {:ok, final} = Jido.Harness.Process.await(info.process_id, 2_000)
      assert ProcessInfo.terminal?(final)
    end)
  end
end
