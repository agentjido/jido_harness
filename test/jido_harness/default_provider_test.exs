defmodule Jido.Harness.DefaultProviderTest do
  # The default provider is application env that every providerless request reads.
  use ExUnit.Case, async: false

  alias Jido.Harness.{Error, Run}

  setup do
    on_exit(fn -> Application.delete_env(:jido_harness, :default_provider) end)
  end

  test "providerless requests use only an explicitly configured default provider" do
    assert {:error, %Error{category: :configuration, message: "no default provider is configured"}} = Run.start("ok")
    assert {:error, %Error{category: :configuration}} = Run.start(%{prompt: "hello"})

    Application.put_env(:jido_harness, :default_provider, :test)

    assert {:ok, run_id} = Run.start("ok", metadata: %{"source" => "default"})
    assert {:ok, %{provider: :test, metadata: %{"source" => "default"}}} = Run.await(run_id, 5_000)
    assert {:ok, %{provider: :test, status: :completed}} = Jido.Harness.run("ok", await_timeout: 5_000)
  end
end
