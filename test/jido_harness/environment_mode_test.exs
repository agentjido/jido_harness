defmodule Jido.Harness.EnvironmentModeTest do
  # These tests replace the process driver and set ambient credentials, which
  # every process in the VM reads.
  use ExUnit.Case, async: false

  # Sessions whose capture driver stops at once fail, and their transports
  # report the stopped process.
  @moduletag :capture_log

  import Jido.Harness.TestHelpers, only: [restore_suite_config: 1, subscribe_signals: 1, cleanup_all: 1]

  alias Jido.Harness.{AdapterSpec, Capabilities}
  alias Jido.Harness.Run
  alias Jido.Harness.Session

  defmodule CaptureAdapter do
    @behaviour Jido.Harness.Adapter

    alias Jido.Harness.ACPAgentSpec
    alias Jido.Harness.TestAdapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :environment_capture,
        name: "Environment capture",
        executable: "fixture",
        acp_agent: ACPAgentSpec.native("fixture-acp", []),
        capabilities: %Capabilities{streaming?: true},
        normalized_options: [],
        provider_options: []
      }
    end

    @impl true
    def status(_config), do: TestAdapter.status(%{})
  end

  defmodule CaptureProcessDriver do
    @behaviour Jido.Harness.ProcessDriver

    @impl true
    def start(spec, _owner) do
      test_pid = Application.fetch_env!(:jido_harness, :environment_mode_test_pid)
      os_pid = System.unique_integer([:positive])

      exec_pid =
        spawn_link(fn ->
          receive do
            :finish -> :ok
          end
        end)

      send(test_pid, {:process_spec, spec})
      send(exec_pid, :finish)
      {:ok, exec_pid, os_pid}
    end

    @impl true
    def send_input(_process, _data), do: :ok

    @impl true
    def signal(_process, _signal), do: :ok
  end

  setup [:restore_suite_config, :subscribe_signals]

  setup do
    Application.put_env(:jido_harness, :providers, %{environment_capture: CaptureAdapter})
    Application.put_env(:jido_harness, :provider_config, %{environment_capture: %{acp_path: "/bin/true"}})
    Application.put_env(:jido_harness, :process_driver, CaptureProcessDriver)
    Application.put_env(:jido_harness, :environment_mode_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:jido_harness, :environment_mode_test_pid)
      # The capture driver's sessions would outlive the restored configuration.
      cleanup_all(%{})
    end)
  end

  test "ACP sessions preserve replacement environment mode" do
    assert {:ok, session_id} =
             Session.start(:environment_capture, %{
               env: %{"RUN_SCOPE" => "scoped"},
               env_mode: :replace,
               metadata: %{test_pid: self()}
             })

    assert_receive {:process_spec,
                    %{
                      env_mode: :replace,
                      env: %{"RUN_SCOPE" => "scoped"},
                      metadata: %{protocol: :acp}
                    }},
                   1_000

    assert_receive {:harness_signal, ^session_id, :session_failed}, 5_000
    assert {:ok, %{state: :failed}} = Session.info(session_id)
  end

  test "ACP finite runs do not import ambient credentials in replacement mode" do
    put_ambient_credentials()

    zai_overlay = capture_run_spec(:zai, %{prompt: "test", env_mode: :overlay})
    assert zai_overlay.env["ANTHROPIC_AUTH_TOKEN"] == "ambient-zai"
    assert zai_overlay.env["ZAI_API_KEY"] == nil

    kimi_overlay = capture_run_spec(:kimi, %{prompt: "test", env_mode: :overlay})
    assert kimi_overlay.env["KIMI_MODEL_NAME"] == "ambient-kimi-model"
    assert kimi_overlay.env["KIMI_MODEL_API_KEY"] == "ambient-kimi-key"

    zai_replace = capture_run_spec(:zai, %{prompt: "test", env_mode: :replace})
    assert zai_replace.env["ANTHROPIC_AUTH_TOKEN"] == nil
    assert zai_replace.env["ZAI_API_KEY"] == nil

    kimi_replace = capture_run_spec(:kimi, %{prompt: "test", env_mode: :replace})
    refute Map.has_key?(kimi_replace.env, "KIMI_MODEL_NAME")
    refute Map.has_key?(kimi_replace.env, "KIMI_MODEL_API_KEY")

    zai_request =
      capture_run_spec(:zai, %{
        prompt: "test",
        env_mode: :replace,
        env: %{"ZAI_API_KEY" => "request-zai"}
      })

    assert zai_request.env["ANTHROPIC_AUTH_TOKEN"] == "request-zai"

    kimi_request =
      capture_run_spec(:kimi, %{
        prompt: "test",
        model: "request-kimi-model",
        env_mode: :replace,
        env: %{"KIMI_MODEL_API_KEY" => "request-kimi-key"}
      })

    assert kimi_request.env["KIMI_MODEL_NAME"] == "request-kimi-model"
    assert kimi_request.env["KIMI_MODEL_API_KEY"] == "request-kimi-key"

    Application.put_env(:jido_harness, :provider_config, %{
      zai: %{env: %{"ZAI_API_KEY" => "configured-zai"}},
      kimi: %{
        env: %{
          "KIMI_MODEL_NAME" => "configured-kimi-model",
          "KIMI_MODEL_API_KEY" => "configured-kimi-key"
        }
      }
    })

    zai_config = capture_run_spec(:zai, %{prompt: "test", env_mode: :replace})
    assert zai_config.env["ANTHROPIC_AUTH_TOKEN"] == "configured-zai"

    kimi_config = capture_run_spec(:kimi, %{prompt: "test", env_mode: :replace})
    assert kimi_config.env["KIMI_MODEL_NAME"] == "configured-kimi-model"
    assert kimi_config.env["KIMI_MODEL_API_KEY"] == "configured-kimi-key"

    zai_unset =
      capture_run_spec(:zai, %{
        prompt: "test",
        env_mode: :overlay,
        env: %{"ZAI_API_KEY" => false}
      })

    assert zai_unset.env["ANTHROPIC_AUTH_TOKEN"] == nil
    assert zai_unset.env["ZAI_API_KEY"] == nil

    kimi_unset =
      capture_run_spec(:kimi, %{
        prompt: "test",
        env_mode: :overlay,
        env: %{"KIMI_MODEL_NAME" => nil, "KIMI_MODEL_API_KEY" => false}
      })

    assert kimi_unset.env["KIMI_MODEL_NAME"] == nil
    assert kimi_unset.env["KIMI_MODEL_API_KEY"] == false
  end

  test "ACP Z.AI and Kimi sessions apply the same replacement credential rules" do
    put_ambient_credentials()

    zai_overlay = capture_acp_spec(:zai, %{env_mode: :overlay})
    assert zai_overlay.env["ANTHROPIC_AUTH_TOKEN"] == "ambient-zai"

    kimi_overlay = capture_acp_spec(:kimi, %{env_mode: :overlay})
    assert kimi_overlay.env["KIMI_MODEL_NAME"] == "ambient-kimi-model"
    assert kimi_overlay.env["KIMI_MODEL_API_KEY"] == "ambient-kimi-key"

    zai_replace = capture_acp_spec(:zai, %{env_mode: :replace})
    assert zai_replace.env["ANTHROPIC_AUTH_TOKEN"] == nil
    assert zai_replace.env["ZAI_API_KEY"] == nil

    kimi_replace = capture_acp_spec(:kimi, %{env_mode: :replace})
    refute Map.has_key?(kimi_replace.env, "KIMI_MODEL_NAME")
    refute Map.has_key?(kimi_replace.env, "KIMI_MODEL_API_KEY")

    zai_request =
      capture_acp_spec(:zai, %{
        env_mode: :replace,
        env: %{"ZAI_API_KEY" => "session-zai"}
      })

    assert zai_request.env["ANTHROPIC_AUTH_TOKEN"] == "session-zai"

    kimi_request =
      capture_acp_spec(:kimi, %{
        model: "session-kimi-model",
        env_mode: :replace,
        env: %{"KIMI_MODEL_API_KEY" => "session-kimi-key"}
      })

    assert kimi_request.env["KIMI_MODEL_NAME"] == "session-kimi-model"
    assert kimi_request.env["KIMI_MODEL_API_KEY"] == "session-kimi-key"

    zai_unset =
      capture_acp_spec(:zai, %{
        env_mode: :overlay,
        env: %{"ZAI_API_KEY" => nil}
      })

    assert zai_unset.env["ANTHROPIC_AUTH_TOKEN"] == nil
    assert zai_unset.env["ZAI_API_KEY"] == nil

    kimi_unset =
      capture_acp_spec(:kimi, %{
        env_mode: :overlay,
        env: %{"KIMI_MODEL_NAME" => false, "KIMI_MODEL_API_KEY" => nil}
      })

    assert kimi_unset.env["KIMI_MODEL_NAME"] == false
    assert kimi_unset.env["KIMI_MODEL_API_KEY"] == nil
  end

  defp capture_run_spec(provider, request) do
    assert {:ok, run_id} = Run.start(provider, request)
    assert_receive {:process_spec, spec}, 1_000
    assert {:ok, %{status: :failed}} = Run.await(run_id, 5_000)
    spec
  end

  defp capture_acp_spec(provider, request) do
    config = Application.get_env(:jido_harness, :provider_config, %{})
    provider_config = config |> Map.get(provider, %{}) |> Map.put(:acp_path, "/bin/true")
    Application.put_env(:jido_harness, :provider_config, Map.put(config, provider, provider_config))

    assert {:ok, session_id} = Session.start(provider, request)
    assert_receive {:process_spec, spec}, 1_000
    assert_receive {:harness_signal, ^session_id, :session_failed}, 5_000
    assert {:ok, %{state: :failed}} = Session.info(session_id)
    spec
  end

  defp put_ambient_credentials do
    put_env("ZAI_API_KEY", "ambient-zai")
    put_env("KIMI_MODEL_NAME", "ambient-kimi-model")
    put_env("KIMI_MODEL_API_KEY", "ambient-kimi-key")
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end
end
