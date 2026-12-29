defmodule Jido.Harness.ConfiguredAdaptersTest.NpmAdapter do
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

defmodule Jido.Harness.ConfiguredAdaptersTest.BrokenSpecAdapter do
  @moduledoc false
  @behaviour Jido.Harness.Adapter

  @impl true
  def spec, do: %Jido.Harness.AdapterSpec{provider: :someone_else, name: "broken", executable: "broken"}

  @impl true
  def status(_config), do: {:ok, %Jido.Harness.ProviderStatus{provider: :broken_fixture}}
end

defmodule Jido.Harness.ConfiguredAdaptersTest do
  # These tests change PATH and register an adapter with an invalid spec, which
  # every provider listing in the VM would report.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Jido.Harness.TestHelpers, only: [restore_suite_config: 1]

  alias Jido.Harness.ConfiguredAdaptersTest.{BrokenSpecAdapter, NpmAdapter}
  alias Jido.Harness.Error

  setup :restore_suite_config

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
