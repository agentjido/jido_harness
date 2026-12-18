defmodule Jido.Harness.RegistryTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.{AdapterSpec, Error, Registry, RequestResolver}
  alias Jido.Harness.Run

  test "registers the built-in harnesses and no shell provider" do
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
