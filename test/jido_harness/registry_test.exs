defmodule Jido.Harness.RegistryTest do
  # These tests replace or remove the provider registry the whole VM uses.
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers, only: [restore_suite_config: 1]

  alias Jido.Harness.{AdapterSpec, Error, Registry, RequestResolver}

  defmodule DuplicateOptionsAdapter do
    @moduledoc false
    def spec,
      do: %AdapterSpec{provider: :duplicate, name: "Duplicate", executable: "x", normalized_options: [:model, :model]}

    def status(_config), do: {:error, :unused}
  end

  defmodule MismatchedAdapter do
    @moduledoc false
    def spec, do: %AdapterSpec{provider: :someone_else, name: "Mismatched", executable: "x"}
    def status(_config), do: {:error, :unused}
  end

  defmodule NotASpecAdapter do
    @moduledoc false
    def spec, do: %{provider: :not_a_spec}
    def status(_config), do: {:error, :unused}
  end

  defmodule SpecOnlyAdapter do
    @moduledoc false
    def spec, do: %AdapterSpec{provider: :spec_only, name: "Spec only", executable: "x"}
  end

  setup :restore_suite_config

  describe "invalid registrations" do
    setup do
      Application.put_env(:jido_harness, :providers, %{
        duplicate: DuplicateOptionsAdapter,
        mismatched: MismatchedAdapter,
        not_a_spec: NotASpecAdapter,
        spec_only: SpecOnlyAdapter,
        string_module: "Elixir.Jido.Harness.Adapters.Codex",
        unloaded: Jido.Harness.NoSuchAdapterModule
      })
    end

    test "lookup rejects unknown providers, non-atoms, and adapters without the v3 callbacks" do
      assert {:error, %Error{category: :configuration, message: "provider is not registered", provider: :nobody}} =
               Registry.lookup(:nobody)

      assert {:error, %Error{category: :validation, message: "provider must be an atom"}} = Registry.lookup("codex")

      for provider <- [:spec_only, :string_module, :unloaded] do
        assert {:error, %Error{message: "provider adapter does not implement the v3 contract", provider: ^provider}} =
                 Registry.lookup(provider)
      end

      assert {:ok, Jido.Harness.Adapters.Codex} = Registry.lookup(:codex)
    end

    test "spec reports invalid metadata, a mismatched provider, and a non-spec value" do
      assert {:error, %Error{category: :validation, message: "normalized option names must be unique"}} =
               Registry.spec(:duplicate)

      assert {:error, %Error{message: "adapter spec provider does not match registry key", provider: :mismatched}} =
               Registry.spec(:mismatched)

      assert {:error, %Error{message: "adapter returned an invalid spec", details: %{value: value}}} =
               Registry.spec(:not_a_spec)

      assert value =~ "not_a_spec"

      assert {:error, %Error{message: "provider is not registered"}} = Registry.spec(:nobody)
    end
  end

  test "registers all thirteen built-in harnesses and no shell provider" do
    Application.delete_env(:jido_harness, :providers)
    providers = Registry.providers()

    assert Map.keys(providers) |> Enum.sort() == [
             :amp,
             :antigravity,
             :antigravity_native,
             :claude,
             :codex,
             :cursor,
             :gemini,
             :grok,
             :kimi,
             :omp,
             :opencode,
             :pi,
             :zai
           ]

    refute Map.has_key?(providers, :shell)

    for provider <- Map.keys(providers) do
      assert {:ok, %AdapterSpec{provider: ^provider}} = Registry.spec(provider)
    end
  end

  test "request precedence is adapter defaults, application defaults, then explicit values" do
    Application.put_env(:jido_harness, :provider_config, %{
      codex: %{request_defaults: %{model: "application-model", sandbox_mode: :read_only}}
    })

    assert {:ok, request} =
             RequestResolver.resolve(:codex, %{
               prompt: "hello",
               model: "explicit-model"
             })

    assert request.model == "explicit-model"
    assert request.sandbox_mode == :read_only
  end
end
