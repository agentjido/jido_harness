defmodule Jido.Harness.SessionRequestTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.{Error, SessionRequest}

  test "rejects malformed requests with the failing field" do
    assert {:error, %Error{category: :validation, message: "session request must be a map", details: %{value: "42"}}} =
             SessionRequest.new(42)

    assert {:error, %Error{message: "session request must be a map"}} = SessionRequest.new([:model])

    assert {:error, %Error{message: "unknown session request option", details: %{key: "temperature"}}} =
             SessionRequest.new(%{"temperature" => 1})

    assert {:error, %Error{message: "unknown session request option", details: %{key: 1}}} =
             SessionRequest.new(%{1 => :one})

    assert {:error, %Error{message: "approval_timeout_ms must be :infinity or a positive integer"}} =
             SessionRequest.new(approval_timeout_ms: 0)

    assert {:error, %Error{message: "provider_options must be a map"}} = SessionRequest.new(provider_options: [])
    assert {:error, %Error{message: "retention must be a map"}} = SessionRequest.new(retention: [journal_dir: "x"])

    for key <- [:model, "cwd"] do
      assert {:error, %Error{message: "provider_options cannot shadow normalized fields", details: %{key: ^key}}} =
               SessionRequest.new(provider_options: %{key => "shadow"})
    end

    assert {:error, %Error{message: "invalid session request"}} = SessionRequest.new(provider_options: %{1 => true})
    assert {:error, %Error{message: "invalid session request"}} = SessionRequest.new(sandbox_mode: :anything)
  end

  test "new! returns the request or raises the validation error" do
    assert %SessionRequest{model: "fixture"} = SessionRequest.new!(model: "fixture")
    assert_raise Error, "unknown session request option", fn -> SessionRequest.new!(mystery: true) end
  end
end
