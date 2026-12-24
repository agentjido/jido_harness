defmodule Jido.Harness.APITest.NpmAdapter do
  @moduledoc false
  @behaviour Jido.Harness.Adapter

  alias Jido.Harness.{ACPAgentSpec, AdapterSpec, ProviderStatus}

  @impl true
  def spec do
    %AdapterSpec{
      provider: :npm_fixture,
      name: "npm fixture",
      executable: "npm-fixture",
      acp_agent: ACPAgentSpec.adapter("npm-fixture-acp", "@fixture/acp@1.0.0")
    }
  end

  @impl true
  def status(config) do
    Map.get_lazy(config, :status, fn ->
      {:ok,
       %ProviderStatus{
         provider: :npm_fixture,
         installed: true,
         compatible: true,
         smoke_ready: true,
         session_ready: Map.get(config, :session_ready)
       }}
    end)
  end

  @impl true
  def install(_config, _options), do: {:ok, %{provider: :npm_fixture, status: :installed}}
end

defmodule Jido.Harness.APITest.BrokenSpecAdapter do
  @moduledoc false
  @behaviour Jido.Harness.Adapter

  @impl true
  def spec, do: %Jido.Harness.AdapterSpec{provider: :someone_else, name: "broken", executable: "broken"}

  @impl true
  def status(_config), do: {:ok, %Jido.Harness.ProviderStatus{provider: :broken_fixture}}
end

defmodule Jido.Harness.APITest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Jido.Harness.TestHelpers

  alias Jido.Harness.APITest.{BrokenSpecAdapter, NpmAdapter}
  alias Jido.Harness.{Error, Run}

  setup context do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-api-test-#{System.unique_integer([:positive])}")
    configure_test_provider(Map.put(context, :journal_dir, journal_dir))
    :ok
  end

  test "keeps the root API focused on one-shot runs and provider discovery" do
    assert Jido.Harness.__info__(:functions) == [
             default_provider: 0,
             install: 1,
             install: 2,
             providers: 0,
             run: 1,
             run: 2,
             run: 3,
             status: 1,
             version: 0
           ]
  end

  test "run blocks for a normalized result" do
    assert {:ok, result} = Jido.Harness.run(:test, "ok", await_timeout: 5_000)
    assert result.status == :completed
    assert result.text == "fixture-ok"
    assert String.starts_with?(result.run_id, "run_")
  end

  test "providerless calls use only an explicitly configured default" do
    assert {:error, %Error{category: :configuration}} = Run.start("ok")

    Application.put_env(:jido_harness, :default_provider, :test)

    assert {:ok, result} = Jido.Harness.run("ok", await_timeout: 5_000)
    assert result.provider == :test
  end

  @tag requirement: "an await timeout does not cancel the run"
  test "an await timeout returns without cancelling the run" do
    assert {:error, :timeout} = Jido.Harness.run(:test, "slow", await_timeout: 10)
    assert [%{state: :running} = info] = Run.list(providers: [:test])
    assert {:ok, %{status: :completed}} = Run.await(info.run_id, 5_000)
  end

  test "installation includes a required ACP adapter" do
    assert {:ok,
            %{
              status: :dry_run,
              components: %{
                cli: %{recipe: %{package: "@openai/codex"}},
                acp: %{recipe: %{package: "@agentclientprotocol/codex-acp@2.10.0"}}
              }
            }} = Jido.Harness.install(:codex, dry_run: true)
  end

  test "Cursor installation previews the official script without running it" do
    assert {:ok,
            %{
              provider: :cursor,
              status: :dry_run,
              components: %{
                acp: nil,
                cli: %{
                  status: :dry_run,
                  recipe: %{
                    source: "https://cursor.com/install",
                    steps: [
                      %{
                        executable: "curl",
                        argv: [
                          "--fail",
                          "--silent",
                          "--show-error",
                          "--location",
                          "--proto-redir",
                          "=https",
                          "https://cursor.com/install",
                          "--output",
                          "<temporary-file>"
                        ]
                      },
                      %{executable: "bash", argv: ["<temporary-file>"]}
                    ]
                  }
                }
              }
            }} = Jido.Harness.install(:cursor, dry_run: true)
  end

  test "omp installation previews the published shell installer without running it" do
    assert {:ok,
            %{
              provider: :omp,
              status: :dry_run,
              components: %{
                acp: nil,
                cli: %{
                  recipe: %{
                    source: "https://omp.sh/install",
                    steps: [
                      %{
                        executable: "curl",
                        argv: [
                          "--fail",
                          "--silent",
                          "--show-error",
                          "--location",
                          "--proto-redir",
                          "=https",
                          "https://omp.sh/install",
                          "--output",
                          "<temporary-file>"
                        ]
                      },
                      %{executable: "bash", argv: ["<temporary-file>"]}
                    ]
                  }
                }
              }
            }} = Jido.Harness.install(:omp, dry_run: true)
  end

  describe "configured adapters" do
    setup do
      register(npm_fixture: NpmAdapter, broken_fixture: BrokenSpecAdapter)
      :ok
    end

    test "an ACP adapter failure after a CLI install reports the completed CLI step" do
      bin = Path.join(System.tmp_dir!(), "jido-harness-npm-#{System.unique_integer([:positive])}")
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "npm"), "#!/bin/sh\necho npm refused >&2\nexit 9\n")
      File.chmod!(Path.join(bin, "npm"), 0o755)
      path = System.get_env("PATH")
      System.put_env("PATH", bin <> ":" <> path)

      on_exit(fn ->
        System.put_env("PATH", path)
        File.rm_rf!(bin)
      end)

      assert {:error, %Error{provider: :npm_fixture, details: %{completed: %{cli: %{status: :installed}}}}} =
               Jido.Harness.install(:npm_fixture, timeout: 5_000)
    end

    test "status normalizes an opaque adapter error" do
      put_config(:npm_fixture, status: {:error, :probe_crashed})

      assert {:error, %Error{category: :provider, provider: :npm_fixture, cause: :probe_crashed} = error} =
               Jido.Harness.status(:npm_fixture)

      assert error.message =~ ":probe_crashed"
    end

    test "status keeps an adapter's report that its ACP entry point is not ready" do
      put_config(:npm_fixture, acp_path: "/bin/sh", session_ready: false)
      assert {:ok, %{session_ready: false}} = Jido.Harness.status(:npm_fixture)

      put_config(:npm_fixture, acp_path: "/bin/sh", session_ready: nil)
      assert {:ok, %{session_ready: true}} = Jido.Harness.status(:npm_fixture)
    end

    test "providers/0 logs a provider whose spec is invalid instead of dropping it silently" do
      log = capture_log(fn -> refute :broken_fixture in Enum.map(Jido.Harness.providers(), & &1.provider) end)
      assert log =~ "Jido.Harness omits provider :broken_fixture"
      assert log =~ "adapter spec provider does not match registry key"
    end
  end

  defp register(adapters) do
    providers = Application.get_env(:jido_harness, :providers, %{})
    Application.put_env(:jido_harness, :providers, Map.merge(providers, Map.new(adapters)))
  end

  defp put_config(provider, config) do
    all = Application.get_env(:jido_harness, :provider_config, %{})
    Application.put_env(:jido_harness, :provider_config, Map.put(all, provider, Map.new(config)))
  end
end
