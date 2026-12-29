defmodule Jido.Harness.IntegrationCaseHelpersTest.UnreadyAdapter do
  @moduledoc false
  @behaviour Jido.Harness.Adapter

  alias Jido.Harness.{ProviderStatus, TestAdapter}

  @impl true
  def spec, do: %{TestAdapter.spec() | provider: :unready}

  @impl true
  def status(_config) do
    {:ok,
     %ProviderStatus{
       provider: :unready,
       installed: true,
       compatible: true,
       authenticated: false,
       smoke_ready: false,
       capabilities: TestAdapter.spec().capabilities,
       executable: "fixture"
     }}
  end
end

defmodule Jido.Harness.IntegrationCaseHelpersTest do
  # IntegrationCase reads OS environment variables and lists every session.
  use ExUnit.Case, async: false

  # Authentication failures stop their transports, which log the stop.
  @moduletag :capture_log

  import ExUnit.CaptureIO
  import Jido.Harness.TestHelpers

  alias Jido.Harness.IntegrationCase
  alias Jido.Harness.IntegrationCaseHelpersTest.UnreadyAdapter
  alias Jido.Harness.LimitedTestAdapter
  alias Jido.Harness.Run
  alias Jido.Harness.Session
  alias Jido.Harness.TestAdapter

  @managed_env [
    "JIDO_HARNESS_INTEGRATION_PROVIDERS",
    "JIDO_HARNESS_INTEGRATION_PROFILE",
    "JIDO_HARNESS_INTEGRATION_STRICT",
    "JIDO_HARNESS_LIVE_SOAK_DURATION_MS",
    "JIDO_HARNESS_LIVE_SOAK_INTERVAL_MS",
    "JIDO_HARNESS_LIVE_SOAK_TURN_TIMEOUT_MS",
    "JIDO_HARNESS_LIVE_SOAK_MAX_TURNS",
    "OPENAI_API_KEY"
  ]

  setup [:cleanup_all, :restore_suite_config]

  setup do
    original = Map.new(@managed_env, &{&1, System.get_env(&1)})
    Enum.each(@managed_env, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(original, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  defp strict!, do: System.put_env("JIDO_HARNESS_INTEGRATION_STRICT", "true")

  # The fake ACP agent rejects session/new until it is authenticated with this method.
  defp require_fixture_login! do
    config = Application.get_env(:jido_harness, :provider_config)
    env = %{"HARNESS_FIXTURE_REQUIRE_AUTH_METHOD" => "fixture_login"}
    Application.put_env(:jido_harness, :provider_config, put_in(config, [:test, :env], env))
  end

  # ACP runs reject max_turns, so resume_turn/2 uses a spec without it.
  defp acp_spec, do: %{TestAdapter.spec() | normalized_options: []}

  defp artifact_dir!(message) do
    assert [_, dir] = Regex.run(~r/redacted artifacts: (.+)$/, message)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp read_json!(dir, name), do: dir |> Path.join(name) |> File.read!() |> Jason.decode!()

  describe "provider and profile selection" do
    test "selected?/1 treats an unset or empty provider list as all providers" do
      assert IntegrationCase.selected?(:test)

      System.put_env("JIDO_HARNESS_INTEGRATION_PROVIDERS", "")
      assert IntegrationCase.selected?(:test)

      System.put_env("JIDO_HARNESS_INTEGRATION_PROVIDERS", "codex,test,")
      assert IntegrationCase.selected?(:test)
      refute IntegrationCase.selected?(:claude)

      System.put_env("JIDO_HARNESS_INTEGRATION_PROVIDERS", "codex")
      refute IntegrationCase.selected?(:test)
      assert IntegrationCase.skip_reason(:test, :status) == "provider not selected"
    end

    test "profile/0 maps known names and falls back to :contract" do
      assert IntegrationCase.profile() == :contract

      for {value, expected} <- [
            {"smoke", :smoke},
            {"lifecycle", :lifecycle},
            {"soak", :soak},
            {"interactive", :interactive},
            {"contract", :contract},
            {"bogus", :contract}
          ] do
        System.put_env("JIDO_HARNESS_INTEGRATION_PROFILE", value)
        assert IntegrationCase.profile() == expected
      end
    end

    test "skip_reason/2 gates each test kind by profile in strict mode" do
      strict!()

      System.put_env("JIDO_HARNESS_INTEGRATION_PROFILE", "smoke")
      assert IntegrationCase.skip_reason(:test, :contract) == "contract profile not selected"
      assert IntegrationCase.skip_reason(:test, :lifecycle) == "lifecycle profile not selected"
      assert IntegrationCase.skip_reason(:test, :interactive) == "interactive profile not selected"
      assert IntegrationCase.skip_reason(:test, :soak) == "live soak profile not selected"
      assert IntegrationCase.skip_reason(:test, :smoke) == false
      assert IntegrationCase.skip_reason(:test, :status) == false

      System.put_env("JIDO_HARNESS_INTEGRATION_PROFILE", "lifecycle")
      assert IntegrationCase.skip_reason(:test, :contract) == false
      assert IntegrationCase.skip_reason(:test, :lifecycle) == false

      System.put_env("JIDO_HARNESS_INTEGRATION_PROFILE", "interactive")
      assert IntegrationCase.skip_reason(:test, :interactive) == false
      assert IntegrationCase.skip_reason(:test, :contract) == "contract profile not selected"
    end

    test "skip_reason/2 outside strict mode requires a resolvable executable" do
      for value <- [nil, "0", "false"] do
        if value, do: System.put_env("JIDO_HARNESS_INTEGRATION_STRICT", value)
        assert IntegrationCase.skip_reason(:test, :status) == "provider executable is unavailable"
      end

      assert IntegrationCase.skip_reason(:unknown_provider, :status) == "provider executable is unavailable"

      config = Application.get_env(:jido_harness, :provider_config)
      Application.put_env(:jido_harness, :provider_config, put_in(config, [:test, :cli_path], "/bin/sh"))
      assert IntegrationCase.skip_reason(:test, :status) == false

      for value <- ["1", "yes"] do
        Application.put_env(:jido_harness, :provider_config, config)
        System.put_env("JIDO_HARNESS_INTEGRATION_STRICT", value)
        assert IntegrationCase.skip_reason(:test, :status) == false
      end
    end
  end

  describe "request and readiness helpers" do
    test "limit_turns/2 caps turns only for providers that accept max_turns" do
      assert IntegrationCase.limit_turns(%{prompt: "x"}, TestAdapter.spec()) ==
               %{prompt: "x", max_turns: 1}

      assert IntegrationCase.limit_turns(%{prompt: "x"}, LimitedTestAdapter.spec()) ==
               %{prompt: "x"}
    end

    test "with_ready_provider/2 passes the registry spec to a ready provider" do
      assert IntegrationCase.with_ready_provider(:test, fn spec -> {:ran, spec.provider} end) == {:ran, :test}
    end

    test "with_ready_provider/2 skips a provider whose status is not ready" do
      providers = Application.get_env(:jido_harness, :providers)
      Application.put_env(:jido_harness, :providers, Map.put(providers, :unready, UnreadyAdapter))

      output =
        capture_io(fn ->
          assert IntegrationCase.with_ready_provider(:unready, fn _spec -> flunk("must not run") end) == :ok
        end)

      assert output =~ "Skipping unavailable unready integration: %Jido.Harness.ProviderStatus{"
      assert output =~ "authenticated: false"
    end

    test "with_ready_provider/2 skips an unknown provider unless strict" do
      output =
        capture_io(fn ->
          assert IntegrationCase.with_ready_provider(:unknown_provider, fn _spec -> flunk("must not run") end) ==
                   :ok
        end)

      assert output =~ "Skipping unavailable unknown_provider integration"

      strict!()

      error =
        assert_raise ExUnit.AssertionError, fn ->
          IntegrationCase.with_ready_provider(:unknown_provider, fn _spec -> flunk("must not run") end)
        end

      assert error.message =~ "unknown_provider integration failed; redacted artifacts: "
      dir = artifact_dir!(error.message)
      assert read_json!(dir, "status.json")["failure_type"] == "unavailable"
    end

    test "acp_session_ready?/1 recognizes only the ACP session ready provider message" do
      assert {:ok, result} = Jido.Harness.run(:test, "fixture", await_timeout: 5_000)
      assert Enum.count(result.signals, &IntegrationCase.acp_session_ready?/1) == 1
      refute IntegrationCase.acp_session_ready?(List.last(result.signals))
    end
  end

  describe "run!/3" do
    test "returns completed and non-auth failed results" do
      assert %{status: :completed, text: "fixture-ok"} = IntegrationCase.run!(:test, %{prompt: "fixture"}, [])

      assert %{status: :failed, error: %{message: "fixture terminal failure"}} =
               IntegrationCase.run!(:test, %{prompt: "fail"}, await_timeout: 5_000)
    end

    test "returns nil for an authentication failure outside strict mode" do
      require_fixture_login!()
      options = [await_timeout: 5_000]

      output = capture_io(fn -> assert IntegrationCase.run!(:test, %{prompt: "fixture"}, options) == nil end)
      assert output =~ "Skipping unavailable test integration: :credentials_unavailable"
    end

    test "returns the failed authentication result in strict mode" do
      strict!()
      require_fixture_login!()
      options = [await_timeout: 5_000]

      assert %{status: :failed, error: %{cause: %{"message" => "fixture authentication required"}}} =
               IntegrationCase.run!(:test, %{prompt: "fixture"}, options)
    end

    test "treats a start error that mentions credentials as unavailable outside strict mode" do
      # The classifier matches the inspected reason, which names the rejected api_key option.
      output = capture_io(fn -> assert IntegrationCase.run!(:test, %{prompt: "x", api_key: "k"}, []) == nil end)
      assert output =~ ":credentials_unavailable"

      strict!()

      error =
        assert_raise ExUnit.AssertionError, fn -> IntegrationCase.run!(:test, %{prompt: "x", api_key: "k"}, []) end

      assert read_json!(artifact_dir!(error.message), "status.json")["failure_type"] == "run_failed"
    end

    test "raises with artifacts when the run cannot start" do
      error =
        assert_raise ExUnit.AssertionError, fn ->
          IntegrationCase.run!(:test, %{prompt: 123}, [])
        end

      dir = artifact_dir!(error.message)
      assert read_json!(dir, "status.json")["failure_type"] == "run_failed"
      assert read_json!(dir, "run.json")["run_id"] == nil
    end
  end

  describe "resume and verification helpers" do
    test "resume_turn/2 resumes the provider session from the first turn" do
      resumed = IntegrationCase.resume_turn(:test, acp_spec())

      assert resumed.status == :completed
      assert resumed.provider_session_id == "acp-fixture-session"
      assert resumed.text == "fixture-ok"
      assert [_first, _resumed] = Run.list(providers: [:test])
    end

    test "resume_turn/2 returns nil when the first turn lacks credentials" do
      require_fixture_login!()

      output =
        capture_io(fn ->
          assert IntegrationCase.resume_turn(:test, acp_spec()) == nil
        end)

      assert output =~ ":credentials_unavailable"
    end

    test "verify_present!/3 skips nil results and runs the verification otherwise" do
      assert IntegrationCase.verify_present!(:test, nil, fn -> flunk("must not run") end) == nil
      assert IntegrationCase.verify_present!(:test, %{run_id: nil}, fn -> :verified end) == :verified
    end

    test "verify!/3 reraises verification failures after writing artifacts" do
      assert {:ok, result} = Jido.Harness.run(:test, "fixture", await_timeout: 5_000)
      artifact_root = Path.join([System.tmp_dir!(), "jido_harness_integration_failures", "test"])
      before = artifact_root |> Path.join("#{result.run_id}-*") |> Path.wildcard()

      assert_raise ExUnit.AssertionError, ~r/verification failed/, fn ->
        IntegrationCase.verify!(:test, result, fn -> flunk("verification failed") end)
      end

      assert [dir] = (artifact_root |> Path.join("#{result.run_id}-*") |> Path.wildcard()) -- before
      on_exit(fn -> File.rm_rf!(dir) end)
      assert read_json!(dir, "status.json")["failure_type"] == "ExUnit.AssertionError"
    end
  end

  describe "await helpers" do
    test "await!/3 returns the result or raises for an unknown run" do
      assert {:ok, run_id} = Run.start(:test, %{prompt: "fixture"})
      assert %{run_id: ^run_id, status: :completed} = IntegrationCase.await!(:test, run_id, 5_000)

      error = assert_raise ExUnit.AssertionError, fn -> IntegrationCase.await!(:test, "run_missing", 100) end
      dir = artifact_dir!(error.message)
      assert Path.basename(dir) =~ ~r/^run_missing-\d+$/
      assert read_json!(dir, "status.json")["failure_type"] == "await_failed"
      assert read_json!(dir, "run.json") == %{"run_id" => "run_missing", "journal_location" => nil, "state" => nil}
    end

    test "await_session_ready/3 waits for idle and fails for closed or unknown sessions" do
      assert {:ok, session_id} = Session.start(:test, %{})

      assert {:ok, %{session_id: ^session_id, state: :idle}} =
               IntegrationCase.await_session_ready(:test, session_id, 5_000)

      assert :ok = Session.close(session_id)

      error =
        assert_raise ExUnit.AssertionError, fn -> IntegrationCase.await_session_ready(:test, session_id, 1_000) end

      assert read_json!(artifact_dir!(error.message), "status.json")["failure_type"] == "session_open_failed"

      error =
        assert_raise ExUnit.AssertionError, fn ->
          IntegrationCase.await_session_ready(:test, "session_missing", 1_000)
        end

      assert read_json!(artifact_dir!(error.message), "status.json")["failure_type"] == "session_open_failed"
    end
  end

  describe "cleanup_since/2" do
    test "cancels and prunes only runs, sessions, and processes started after the baseline" do
      assert {:ok, old_run} = Run.start(:test, %{prompt: "wait"})
      assert {:ok, old_session} = Session.start(:test, %{})
      baseline = IntegrationCase.cleanup_baseline()

      assert MapSet.member?(baseline.runs, old_run)
      assert MapSet.member?(baseline.sessions, old_session)

      assert {:ok, new_run} = Run.start(:test, %{prompt: "wait"})
      assert {:ok, finished_run} = Run.start(:test, %{prompt: "fixture"})
      assert {:ok, _result} = Run.await(finished_run, 5_000)
      assert {:ok, new_session} = Session.start(:test, %{})

      assert {:ok, test_process} =
               Jido.Harness.Process.start(%{executable: "/bin/sleep", argv: ["30"], metadata: %{provider: :test}})

      assert {:ok, other_process} =
               Jido.Harness.Process.start(%{executable: "/bin/sleep", argv: ["30"], metadata: %{provider: :other}})

      assert :ok = IntegrationCase.cleanup_since(:test, baseline)

      assert {:error, _} = Run.info(new_run)
      assert {:error, _} = Run.info(finished_run)
      assert {:error, _} = Session.info(new_session)
      assert {:error, _} = Jido.Harness.Process.info(test_process)

      assert {:ok, %{state: :running}} = Run.info(old_run)
      assert {:ok, %{state: state}} = Session.info(old_session)
      refute state in [:closed, :failed, :cancelled]
      assert {:ok, %{state: :running}} = Jido.Harness.Process.info(other_process)
    end
  end

  describe "unavailable!/2 and failure!/3" do
    test "unavailable!/2 prints outside strict mode and raises in strict mode" do
      assert capture_io(fn -> assert IntegrationCase.unavailable!(:test, :offline) == :ok end) ==
               "Skipping unavailable test integration: :offline\n"

      strict!()
      error = assert_raise ExUnit.AssertionError, fn -> IntegrationCase.unavailable!(:test, :offline) end
      assert error.message =~ "test integration failed; redacted artifacts: "
      assert read_json!(artifact_dir!(error.message), "status.json")["failure_type"] == "unavailable"
    end

    test "failure!/3 classifies the failure type of the reason" do
      for {reason, expected} <- [
            {%Jido.Harness.Error{message: "boom", category: :execution}, "Jido.Harness.Error"},
            {{:custom_kind, :detail}, "custom_kind"},
            {:plain_atom, "integration_failure"}
          ] do
        error = assert_raise ExUnit.AssertionError, fn -> IntegrationCase.failure!(:test, nil, reason) end
        dir = artifact_dir!(error.message)
        assert Path.basename(dir) =~ ~r/^no-run-\d+$/
        assert read_json!(dir, "status.json")["failure_type"] == expected
      end
    end
  end

  describe "write_failure_artifacts/3" do
    test "writes redacted status, run, and signal files into a private directory" do
      System.put_env("OPENAI_API_KEY", "fixture-credential-value")

      assert {:ok, result} =
               Jido.Harness.run(:test, "harness-live-soak- fixture-credential-value", await_timeout: 5_000)

      assert result.text == "fixture-credential-value"

      dir = IntegrationCase.write_failure_artifacts(:test, result.run_id, {:verification, :mismatch})
      on_exit(fn -> File.rm_rf!(dir) end)

      assert File.stat!(dir).mode |> Bitwise.band(0o777) == 0o700

      for name <- ["status.json", "run.json", "signals.jsonl"] do
        assert File.stat!(Path.join(dir, name)).mode |> Bitwise.band(0o777) == 0o600
      end

      assert %{
               "provider" => "test",
               "failure_type" => "verification",
               "status" => %{
                 "provider" => "test",
                 "installed" => true,
                 "authenticated" => true,
                 "resume" => true,
                 "native_cancel" => false,
                 "executable" => "fixture"
               }
             } = read_json!(dir, "status.json")

      assert {:ok, info} = Run.info(result.run_id)

      assert read_json!(dir, "run.json") == %{
               "run_id" => result.run_id,
               "journal_location" => info.journal_dir,
               "state" => "completed"
             }

      contents = File.read!(Path.join(dir, "signals.jsonl"))
      refute contents =~ "fixture-credential-value"
      assert contents =~ "[REDACTED]"

      signals = contents |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      assert {:ok, replayed} = Run.replay(result.run_id, limit: 10_000)
      assert length(signals) == length(replayed)
      assert Enum.all?(signals, &(&1["raw"] == nil))
    end

    test "writes empty signals and an error status for an unknown provider without a run" do
      dir = IntegrationCase.write_failure_artifacts(:unknown_provider, nil, :boom)
      on_exit(fn -> File.rm_rf!(dir) end)

      assert read_json!(dir, "status.json") == %{
               "provider" => "unknown_provider",
               "failure_type" => "integration_failure",
               "status" => %{"provider" => "unknown_provider", "status" => "error"}
             }

      assert read_json!(dir, "run.json") == %{"run_id" => nil, "journal_location" => nil, "state" => nil}
      assert File.read!(Path.join(dir, "signals.jsonl")) == ""
    end
  end

  describe "live_soak!/1" do
    setup do
      System.put_env("JIDO_HARNESS_LIVE_SOAK_INTERVAL_MS", "1")
      System.put_env("JIDO_HARNESS_LIVE_SOAK_TURN_TIMEOUT_MS", "5000")
      :ok
    end

    test "stops at the duration deadline when no turn limit is set" do
      System.put_env("JIDO_HARNESS_LIVE_SOAK_DURATION_MS", "150")
      System.put_env("JIDO_HARNESS_LIVE_SOAK_INTERVAL_MS", "50")

      output =
        capture_io(fn ->
          assert %{provider: :test, protocol: :acp, turns: turns, provider_session_id: "acp-fixture-session"} =
                   IntegrationCase.live_soak!(:test)

          send(self(), {:turns, turns})
        end)

      assert_received {:turns, turns}
      assert turns >= 1
      assert output =~ "Live ACP soak test: turn 1 completed"
      assert Enum.all?(Session.list(providers: [:test]), &(&1.state == :closed))
    end

    test "treats empty soak environment values as defaults" do
      System.put_env("JIDO_HARNESS_LIVE_SOAK_DURATION_MS", "100")
      System.put_env("JIDO_HARNESS_LIVE_SOAK_TURN_TIMEOUT_MS", "")
      System.put_env("JIDO_HARNESS_LIVE_SOAK_MAX_TURNS", "")

      capture_io(fn ->
        assert %{provider: :test, protocol: :acp, turns: turns} = IntegrationCase.live_soak!(:test)
        assert turns >= 1
      end)
    end

    test "rejects invalid soak environment values" do
      for {name, value} <- [
            {"JIDO_HARNESS_LIVE_SOAK_DURATION_MS", "0"},
            {"JIDO_HARNESS_LIVE_SOAK_INTERVAL_MS", "-1"},
            {"JIDO_HARNESS_LIVE_SOAK_TURN_TIMEOUT_MS", "soon"},
            {"JIDO_HARNESS_LIVE_SOAK_MAX_TURNS", "1.5"}
          ] do
        original = System.get_env(name)
        System.put_env(name, value)

        error = assert_raise ExUnit.AssertionError, fn -> IntegrationCase.live_soak!(:test) end
        dir = artifact_dir!(error.message)
        assert read_json!(dir, "status.json")["failure_type"] == "invalid_integration_environment"

        if original, do: System.put_env(name, original), else: System.delete_env(name)
      end

      assert Session.list(providers: [:test]) == []
    end

    test "returns nil when the session cannot open for credentials outside strict mode" do
      System.put_env("JIDO_HARNESS_LIVE_SOAK_MAX_TURNS", "2")
      require_fixture_login!()

      output = capture_io(fn -> assert IntegrationCase.live_soak!(:test) == nil end)
      assert output =~ "Skipping unavailable test integration: :credentials_unavailable"
      refute output =~ "turn 1 completed"
      assert [%{state: :failed}] = Session.list(providers: [:test])
    end

    test "fails when the session cannot open for credentials in strict mode" do
      strict!()
      System.put_env("JIDO_HARNESS_LIVE_SOAK_MAX_TURNS", "2")
      require_fixture_login!()

      error = assert_raise ExUnit.AssertionError, fn -> IntegrationCase.live_soak!(:test) end
      assert read_json!(artifact_dir!(error.message), "status.json")["failure_type"] == "session_open_failed"
    end

    test "fails when the session cannot start" do
      error = assert_raise ExUnit.AssertionError, fn -> IntegrationCase.live_soak!(:unknown_provider) end
      assert read_json!(artifact_dir!(error.message), "status.json")["failure_type"] == "session_start_failed"
    end
  end
end
