defmodule Mix.Tasks.JidoHarness.CheckTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.{ACPAgentSpec, AdapterSpec, Capabilities, Error, ProviderStatus}
  alias Jido.Harness.Adapters.Codex
  alias Mix.Tasks.JidoHarness.Check

  defmodule MissingAdapter do
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :check_missing,
        name: "Missing check fixture",
        executable: "missing-check-fixture",
        capabilities: %Capabilities{},
        install: %{npm: "missing-check-fixture"}
      }
    end

    @impl true
    def status(_config) do
      send(Application.fetch_env!(:jido_harness, :check_task_test_owner), :status_checked)

      {:ok,
       %ProviderStatus{
         provider: :check_missing,
         installed: false,
         compatible: false,
         authenticated: :unknown,
         smoke_ready: false,
         capabilities: spec().capabilities
       }}
    end
  end

  defmodule ReadyAdapter do
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :check_ready,
        name: "Ready check fixture",
        executable: "ready-check-fixture",
        acp_agent: ACPAgentSpec.native("/bin/sh", []),
        capabilities: %Capabilities{}
      }
    end

    @impl true
    def status(_config) do
      {:ok,
       %ProviderStatus{
         provider: :check_ready,
         installed: true,
         compatible: true,
         authenticated: true,
         smoke_ready: true,
         capabilities: spec().capabilities,
         version: "9.9.9",
         executable: "/opt/ready-check-fixture"
       }}
    end
  end

  defmodule RaisingAdapter do
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :check_raising,
        name: "Raising check fixture",
        executable: "raising-check-fixture",
        capabilities: %Capabilities{},
        install: %{script: "https://example.invalid/install.sh"}
      }
    end

    @impl true
    def status(_config), do: raise("status probe exploded")
  end

  defmodule ThrowingAdapter do
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :check_throwing,
        name: "Throwing check fixture",
        executable: "throwing-check-fixture",
        capabilities: %Capabilities{}
      }
    end

    @impl true
    def status(_config), do: throw(:status_thrown)
  end

  defmodule FailingAdapter do
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :check_failing,
        name: "Failing check fixture",
        executable: "failing-check-fixture",
        acp_agent: ACPAgentSpec.adapter("failing-check-acp", "failing-check-acp@1.2.3"),
        capabilities: %Capabilities{},
        install: %{npm: "failing-check-fixture", npm_args: ["--force"]}
      }
    end

    @impl true
    def status(_config), do: {:error, Error.new(:provider, "version probe failed")}
  end

  defmodule OpaqueAdapter do
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :check_opaque,
        name: "Opaque check fixture",
        executable: "opaque-check-fixture",
        docs_url: "https://docs.example.invalid/opaque",
        capabilities: %Capabilities{}
      }
    end

    @impl true
    def status(_config), do: {:error, {:probe_crashed, 42}}
  end

  @fixtures %{
    check_missing: MissingAdapter,
    check_ready: ReadyAdapter,
    check_raising: RaisingAdapter,
    check_throwing: ThrowingAdapter,
    check_failing: FailingAdapter,
    check_opaque: OpaqueAdapter
  }

  setup do
    shell = Mix.shell()
    providers = Application.get_env(:jido_harness, :providers, %{})

    Mix.shell(Mix.Shell.Process)
    Application.put_env(:jido_harness, :check_task_test_owner, self())
    Application.put_env(:jido_harness, :providers, Map.merge(Map.new(providers), @fixtures))
    Mix.Task.reenable("jido_harness.check")

    on_exit(fn ->
      Mix.shell(shell)
      Application.put_env(:jido_harness, :providers, providers)
      Application.delete_env(:jido_harness, :check_task_test_owner)
      Mix.Task.reenable("jido_harness.check")
    end)

    :ok
  end

  test "checks readiness and prints installation guidance without live work" do
    assert :ok = Mix.Task.run("jido_harness.check", ["--providers", "check_missing"])

    assert_received :status_checked
    refute_received :run_called

    output = shell_output()
    assert output =~ "check_missing"
    assert output =~ "npm install --global missing-check-fixture"
    assert output =~ "jido_harness.chat"
  end

  test "provider selection is bounded by registered names and preserves order" do
    specs = [MissingAdapter.spec(), Codex.spec()]

    assert Enum.map(Check.select_providers("codex,check_missing,codex", specs), & &1.provider) == [
             :codex,
             :check_missing
           ]

    assert_raise Mix.Error, ~r/unknown providers: invented/, fn ->
      Check.select_providers("invented", specs)
    end
  end

  test "strict mode rejects unavailable providers" do
    assert_raise Mix.Error, ~r/harness check failed: check_missing/, fn ->
      Mix.Task.run("jido_harness.check", ["--providers", "check_missing", "--strict"])
    end
  end

  test "the report shows ready rows and turns status failures into errors with install guidance" do
    providers = "check_ready,check_raising,check_throwing,check_failing,check_opaque"
    assert :ok = Mix.Task.run("jido_harness.check", ["--providers", providers])

    {info, errors} = shell_messages()

    assert [ready_row] = Enum.filter(info, &String.starts_with?(&1, "check_ready "))
    assert String.split(ready_row) == ["check_ready", "yes", "yes", "yes", "yes", "yes", "9.9.9"]
    refute Enum.any?(info, &(&1 =~ "install check_ready"))

    assert errors == [
             "check_raising: status probe exploded",
             "check_throwing: throw: :status_thrown",
             "check_failing: version probe failed",
             "check_opaque: provider status check failed: {:probe_crashed, 42}"
           ]

    assert "  install check_raising CLI: download https://example.invalid/install.sh and run it with bash" in info
    assert "  install check_throwing CLI: see provider documentation" in info
    assert "  install check_failing CLI: npm install --global --force failing-check-fixture" in info
    assert "  install check_failing ACP: npm install --global failing-check-acp@1.2.3" in info
    assert "  install check_opaque CLI: https://docs.example.invalid/opaque" in info

    # No row reports unknown authentication, so the cached-login hint is omitted.
    refute Enum.any?(info, &(&1 =~ "jido_harness.chat"))
  end

  test "JSON output reports readiness fields for each status and errors for failed probes" do
    assert :ok =
             Mix.Task.run("jido_harness.check", [
               "-p",
               "check_ready,check_missing,check_failing",
               "--json"
             ])

    {[json], []} = shell_messages()

    assert %{"providers" => [ready, missing, failing]} = Jason.decode!(json)

    assert ready == %{
             "provider" => "check_ready",
             "installed" => true,
             "compatible" => true,
             "authenticated" => true,
             "acp_ready" => true,
             "ready" => true,
             "version" => "9.9.9",
             "executable" => "/opt/ready-check-fixture",
             "acp_executable" => "/bin/sh",
             "acp_source" => "native"
           }

    assert %{
             "provider" => "check_missing",
             "installed" => false,
             "authenticated" => "unknown",
             "acp_ready" => false,
             "ready" => false,
             "acp_executable" => nil,
             "acp_source" => nil
           } = missing

    assert failing == %{"provider" => "check_failing", "error" => "version probe failed"}
  end

  test "strict mode passes when every selected provider is ready and names only failures otherwise" do
    assert :ok = Mix.Task.run("jido_harness.check", ["--providers", "check_ready", "--strict"])

    Mix.Task.reenable("jido_harness.check")

    error =
      assert_raise Mix.Error, fn ->
        Mix.Task.run("jido_harness.check", ["--providers", "check_ready,check_raising,check_failing", "--strict"])
      end

    assert error.message == "harness check failed: check_raising,check_failing"
  end

  test "unknown switches and positional arguments are rejected before any status probe" do
    assert_raise Mix.Error, ~r/invalid check options: \[\{"--bogus", nil\}\]/, fn ->
      Mix.Task.run("jido_harness.check", ["--providers", "check_missing", "--bogus"])
    end

    Mix.Task.reenable("jido_harness.check")

    assert_raise Mix.Error, ~r/invalid check options: \[\{"codex", nil\}\]/, fn ->
      Mix.Task.run("jido_harness.check", ["codex"])
    end

    refute_received :status_checked
  end

  test "an empty, blank, or all selector keeps every spec and a separator-only list is rejected" do
    specs = [MissingAdapter.spec(), Codex.spec()]

    for selector <- [nil, "", "all"], do: assert(Check.select_providers(selector, specs) == specs)

    assert_raise Mix.Error, ~r/--providers must contain at least one name/, fn ->
      Check.select_providers(" , ,", specs)
    end

    assert_raise Mix.Error, ~r/unknown providers: nope,other; available: check_missing,codex/, fn ->
      Check.select_providers("codex, nope ,other", specs)
    end
  end

  defp shell_messages do
    receive_levels([])
    |> Enum.reverse()
    |> Enum.split_with(fn {level, _message} -> level == :info end)
    |> then(fn {info, errors} -> {Enum.map(info, &elem(&1, 1)), Enum.map(errors, &elem(&1, 1))} end)
  end

  defp receive_levels(messages) do
    receive do
      {:mix_shell, level, [message]} when is_binary(message) -> receive_levels([{level, message} | messages])
    after
      0 -> messages
    end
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
