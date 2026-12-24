defmodule Mix.Tasks.JidoHarness.ChatTest do
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers

  alias Jido.Harness.Adapters.Codex
  alias Jido.Harness.TestAdapter
  alias Mix.Tasks.JidoHarness.Chat

  setup context do
    shell = Mix.shell()
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-chat-test-#{System.unique_integer([:positive])}")

    configure_test_provider(Map.put(context, :journal_dir, journal_dir))
    Mix.shell(Mix.Shell.Process)
    Mix.Task.reenable("jido_harness.chat")

    on_exit(fn ->
      Mix.shell(shell)
      Mix.Task.reenable("jido_harness.chat")
    end)

    :ok
  end

  test "uses a minimal default prompt and validates timeout" do
    {options, "test", "Reply with exactly: ready"} = Chat.parse_args(["test"])
    assert options[:timeout] == 300

    assert_raise Mix.Error, ~r/--timeout must be a positive integer/, fn ->
      Chat.parse_args(["test", "--timeout", "0"])
    end
  end

  test "selects exactly one registered provider without creating atoms" do
    specs = [TestAdapter.spec(), Codex.spec()]

    assert Chat.select_provider("codex", specs) == :codex

    assert_raise Mix.Error, ~r/unknown provider: all/, fn ->
      Chat.select_provider("all", specs)
    end
  end

  test "runs one live-style query and prints a compact result" do
    assert :ok = Mix.Task.run("jido_harness.chat", ["test", "hello", "--timeout", "5"])

    output = shell_output()
    assert output =~ "[test] ok run_id=run_"
    assert output =~ "fixture-ok"
  end

  test "fails after reporting an unsuccessful provider" do
    assert_raise Mix.Error, ~r/chat failed: test/, fn ->
      Mix.Task.run("jido_harness.chat", ["test", "fail", "--timeout", "5"])
    end
  end

  test "argument parsing requires a provider, rejects unknown switches, and joins prompt words" do
    assert_raise Mix.Error, ~r/usage: mix jido_harness.chat PROVIDER/, fn -> Chat.parse_args([]) end
    assert_raise Mix.Error, ~r/usage: mix jido_harness.chat PROVIDER/, fn -> Chat.parse_args(["--json"]) end

    assert_raise Mix.Error, ~r/invalid chat options: \[\{"--model", nil\}\]/, fn ->
      Chat.parse_args(["test", "--model", "x"])
    end

    assert {options, "codex", "say two words"} = Chat.parse_args(["codex", "say", "two", "words", "--json"])
    assert options[:json] == true
    assert options[:timeout] == 300
  end

  test "JSON output carries the run identity and text of a completed chat" do
    assert :ok = Mix.Task.run("jido_harness.chat", ["test", "hello", "--timeout", "5", "--json"])

    assert %{"ok" => true, "provider" => "test", "status" => "completed", "text" => "fixture-ok", "error" => nil} =
             outcome = shell_output() |> Jason.decode!()

    assert "run_" <> _rest = outcome["run_id"]
  end

  test "a request the run layer rejects is reported without a run and fails the task" do
    assert_raise Mix.Error, ~r/chat failed: test/, fn ->
      Mix.Task.run("jido_harness.chat", ["test", "", "--timeout", "5", "--json"])
    end

    assert %{
             "ok" => false,
             "provider" => "test",
             "run_id" => nil,
             "status" => "failed",
             "text" => "",
             "error" => "prompt must be a non-empty string"
           } = shell_output() |> Jason.decode!()
  end

  defp shell_output do
    receive_shell([])
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp receive_shell(messages) do
    receive do
      {:mix_shell, _level, [message]} when is_binary(message) -> receive_shell([message | messages])
      _other -> receive_shell(messages)
    after
      0 -> messages
    end
  end
end
