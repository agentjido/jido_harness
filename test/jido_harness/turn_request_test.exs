defmodule Jido.Harness.TurnRequestTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.{Error, TurnRequest}

  test "accepts string keys, keyword lists, and existing structs" do
    assert {:ok, %TurnRequest{prompt: "hello", metadata: %{"source" => "test"}} = request} =
             TurnRequest.new(%{"prompt" => "hello", "metadata" => %{"source" => "test"}})

    assert {:ok, ^request} = TurnRequest.new(request)
    assert {:ok, %TurnRequest{prompt: "listed"}} = TurnRequest.new(prompt: "listed")
    assert %TurnRequest{prompt: "bang"} = TurnRequest.new!("bang")
  end

  test "reads text from content blocks with atom or string keys" do
    request = TurnRequest.new!(%{content: [%{"type" => "text", "text" => "one"}, %{type: :text, text: "two"}]})
    assert TurnRequest.text(request) == "one\ntwo"
  end

  test "rejects malformed input with the failing field" do
    assert {:error,
            %Error{category: :validation, message: "turn request must be text or a map", details: %{value: "42"}}} =
             TurnRequest.new(42)

    assert {:error, %Error{message: "turn request must be text or a map"}} = TurnRequest.new([:prompt])

    assert {:error, %Error{message: "unknown turn request option", details: %{key: "temperature"}}} =
             TurnRequest.new(%{"temperature" => 1})

    assert {:error, %Error{message: "unknown turn request option", details: %{key: :temperature}}} =
             TurnRequest.new(prompt: "hi", temperature: 1)

    assert {:error, %Error{message: "provider_options must be a map"}} =
             TurnRequest.new(prompt: "hi", provider_options: [mode: :fast])

    for key <- [:prompt, "metadata"] do
      assert {:error, %Error{message: "provider_options cannot shadow normalized fields", details: %{key: ^key}}} =
               TurnRequest.new(prompt: "hi", provider_options: %{key => "shadow"})
    end

    assert {:error, %Error{message: "invalid turn request"}} =
             TurnRequest.new(prompt: "hi", provider_options: %{1 => true})

    assert {:error, %Error{message: "invalid turn request"}} = TurnRequest.new(prompt: "hi", reasoning_effort: :maximum)
  end

  test "requires either a non-empty prompt or content blocks, not both" do
    message = "turn requires either a non-empty prompt or content blocks"

    for attrs <- [%{prompt: "   "}, %{}, %{content: []}, %{prompt: "both", content: [%{type: "text", text: "x"}]}] do
      assert {:error, %Error{message: ^message}} = TurnRequest.new(attrs)
    end

    assert_raise Error, message, fn -> TurnRequest.new!(%{prompt: ""}) end
  end

  test "text joins only text content blocks" do
    request =
      TurnRequest.new!(%{
        content: [
          %{type: :text, text: "first"},
          %{"type" => "image", "data" => "..."},
          %{type: "text", text: "second"},
          %{type: "text"}
        ]
      })

    assert TurnRequest.text(request) == "first\nsecond\n"
    assert TurnRequest.text(TurnRequest.new!("prompt wins")) == "prompt wins"
  end
end
