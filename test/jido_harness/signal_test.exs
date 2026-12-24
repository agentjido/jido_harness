require Jido.Harness.Signal.Definition

Jido.Harness.Signal.Definition.define(Jido.Harness.SignalTest.ProbeEvent, "jido.harness.test.probe_event")

defmodule Jido.Harness.SignalTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Adapter.Message
  alias Jido.Harness.Signal
  alias Jido.Harness.SignalFactory
  alias Jido.Harness.SignalTest.ProbeEvent

  test "Signals come from the jido 3 package, not jido_signal" do
    assert Application.get_application(Jido.Signal) == :jido
    assert Application.get_application(Jido.Signal.Codec) == :jido
    refute :jido_signal in Application.spec(:jido_harness, :applications)
  end

  test "adapter payloads keep booleans and stringify other atoms" do
    message =
      Message.new!(type: :structured_output, payload: %{"value" => %{"ok" => true, "done" => false, "mode" => :fast}})

    signal = Signal.from_adapter(message, :run, "run_1", :test, 1, %{})

    assert {:ok, %{data: %{"payload" => %{"value" => value}}}} = signal
    assert value == %{"ok" => true, "done" => false, "mode" => "fast"}
  end

  test "terminal predicates accept Signals and type strings and reject other values" do
    run_completed = SignalFactory.fact(:run_completed)
    session_closed = SignalFactory.fact(:session_closed, %{resource: :session})
    turn_failed = SignalFactory.fact(:turn_failed, %{resource: :session, turn_id: "turn_1"})
    text_delta = SignalFactory.fact(:output_text_delta)

    assert Signal.run_terminal?(run_completed)
    refute Signal.run_terminal?(session_closed)

    assert Signal.session_terminal?(session_closed)
    assert Signal.session_terminal?("jido.harness.session.cancelled")
    refute Signal.session_terminal?(run_completed)
    refute Signal.session_terminal?(:closed)

    assert Signal.turn_terminal?(turn_failed)
    assert Signal.turn_terminal?("jido.harness.turn.interrupted")
    refute Signal.turn_terminal?(text_delta)
    refute Signal.turn_terminal?("jido.harness.run.completed")
    refute Signal.turn_terminal?(nil)

    assert Signal.terminal?(session_closed)
    refute Signal.terminal?(turn_failed)
  end

  test "adapter messages become ordered resource Signals with a turn subject" do
    message =
      Message.new!(
        type: :output_text_delta,
        turn_id: "turn_7",
        provider_session_id: "provider-session",
        timestamp: "2026-12-24T00:00:00Z",
        payload: %{text: "hello"}
      )

    assert {:ok, signal} = Signal.from_adapter(message, :session, "session_1", :test, 3)

    assert Signal.kind(signal) == :output_text_delta
    assert Signal.sequence(signal) == 3
    assert signal.subject == "turn:" <> Base.url_encode64("turn_7", padding: false)
    assert signal.source == "urn:jido:harness:session:" <> Base.url_encode64("session_1", padding: false)

    assert signal.data == %{
             "session_id" => "session_1",
             "provider" => "test",
             "provider_session_id" => "provider-session",
             "turn_id" => "turn_7",
             "sequence" => 3,
             "payload" => %{"text" => "hello"},
             "metadata" => %{}
           }
  end

  test "struct and atom metadata are stored as plain string-keyed data" do
    message = Message.new!(type: :usage, timestamp: "2026-12-24T00:00:00Z")
    metadata = %{origin: URI.parse("https://example.invalid/path"), mode: :fast, tags: [:a, "b"]}

    assert {:ok, signal} = Signal.from_adapter(message, :run, "run_1", :test, 1, metadata)

    assert signal.subject == nil
    assert %{"mode" => "fast", "tags" => ["a", "b"], "origin" => origin} = signal.data["metadata"]
    assert origin["host"] == "example.invalid"
    assert origin["scheme"] == "https"
    assert origin["path"] == "/path"
  end

  test "defined Signal types derive their data schema URN and reject unknown data keys" do
    assert ProbeEvent.type() == "jido.harness.test.probe_event"
    assert ProbeEvent.dataschema() == "urn:jido:harness:schema:test_probe_event:1"
    assert ProbeEvent.default_source() == "urn:jido:harness:local"

    assert {:ok, signal} = ProbeEvent.new(%{"run_id" => "run_1", "sequence" => 1})
    assert signal.type == "jido.harness.test.probe_event"
    assert signal.data["payload"] == %{}

    assert {:error, _reason} = ProbeEvent.new(%{"run_id" => "run_1", "sequence" => 1, "extra" => true})
    assert {:error, _reason} = ProbeEvent.new(%{"run_id" => "", "sequence" => 1})
    assert {:error, _reason} = ProbeEvent.new(%{"run_id" => "run_1", "sequence" => 0})
  end
end
