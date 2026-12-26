defmodule Jido.Harness.RegistryTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.{AdapterSpec, Error, Registry, RequestResolver}
  alias Jido.Harness.Run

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

  describe "invalid registrations" do
    setup do
      original = Application.get_env(:jido_harness, :providers)

      Application.put_env(:jido_harness, :providers, %{
        duplicate: DuplicateOptionsAdapter,
        mismatched: MismatchedAdapter,
        not_a_spec: NotASpecAdapter,
        spec_only: SpecOnlyAdapter,
        string_module: "Elixir.Jido.Harness.Adapters.Codex",
        unloaded: Jido.Harness.NoSuchAdapterModule
      })

      on_exit(fn ->
        if original,
          do: Application.put_env(:jido_harness, :providers, original),
          else: Application.delete_env(:jido_harness, :providers)
      end)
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

  test "providerless requests require an explicit default provider" do
    original = Application.get_env(:jido_harness, :default_provider)
    Application.delete_env(:jido_harness, :default_provider)
    on_exit(fn -> if original, do: Application.put_env(:jido_harness, :default_provider, original) end)

    assert {:error, %Error{category: :configuration}} =
             Run.start(%{prompt: "hello"})
  end

  test "request precedence is adapter defaults, application defaults, then explicit values" do
    original = Application.get_env(:jido_harness, :provider_config)

    Application.put_env(:jido_harness, :provider_config, %{
      codex: %{request_defaults: %{model: "application-model", sandbox_mode: :read_only}}
    })

    on_exit(fn ->
      if original,
        do: Application.put_env(:jido_harness, :provider_config, original),
        else: Application.delete_env(:jido_harness, :provider_config)
    end)

    assert {:ok, request} =
             RequestResolver.resolve(:codex, %{
               prompt: "hello",
               model: "explicit-model"
             })

    assert request.model == "explicit-model"
    assert request.sandbox_mode == :read_only
  end
end
