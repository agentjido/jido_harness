defmodule Jido.Harness.JSONSchemaTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.{Error, JSONSchema, StructuredOutput}

  defp failure_kind({:error, %Error{category: :validation, details: %{failure_kind: kind, field: :structured_output}}}),
    do: kind

  defp failure_kind(other), do: flunk("expected a structured-output validation error, got: #{inspect(other)}")

  describe "admit/1" do
    test "rejects non-map schemas and schemas that cannot be encoded as JSON" do
      assert {:error, %Error{message: "structured-output schema is not supported"}} = JSONSchema.admit([])
      assert failure_kind(JSONSchema.admit("schema")) == :schema_not_object
      assert failure_kind(JSONSchema.admit(%{"const" => {:tuple}})) == :schema_not_json
      assert failure_kind(JSONSchema.admit(%{"title" => <<0xFF>>})) == :schema_not_json
    end

    test "rejects schemas whose encoded size exceeds the byte ceiling" do
      assert failure_kind(JSONSchema.admit(%{"description" => String.duplicate("a", 65_537)})) ==
               :schema_too_large

      assert :ok = JSONSchema.admit(%{"description" => String.duplicate("a", 1_000)})
    end

    test "rejects non-string keys and unsupported keywords" do
      assert failure_kind(JSONSchema.admit(%{type: "string"})) == :non_string_schema_key
      assert failure_kind(JSONSchema.admit(%{"type" => "string", "format" => "email"})) == :unsupported_schema_keyword
    end

    test "admits every primitive type and unique type unions, and rejects invalid types" do
      for type <- ~w(null boolean object array number integer string) do
        assert :ok = JSONSchema.admit(%{"type" => type})
      end

      assert :ok = JSONSchema.admit(%{"type" => ["string", "null"]})

      for type <- ["date", [], ["string", "string"], ["string", "date"], 1] do
        assert failure_kind(JSONSchema.admit(%{"type" => type})) == :invalid_schema_type
      end
    end

    test "rejects required lists that are not unique declared string property names" do
      properties = %{"a" => %{"type" => "string"}, "b" => %{"type" => "string"}}

      assert :ok = JSONSchema.admit(%{"properties" => properties, "required" => ["a", "b"]})

      for required <- [["a", "a"], ["c"], [1], "a"] do
        assert failure_kind(JSONSchema.admit(%{"properties" => properties, "required" => required})) ==
                 :invalid_required_properties
      end

      assert failure_kind(JSONSchema.admit(%{"required" => ["a"]})) == :invalid_required_properties
    end

    test "rejects malformed and inverted scalar limits" do
      assert :ok =
               JSONSchema.admit(%{
                 "minLength" => 1,
                 "maxLength" => 1,
                 "minimum" => -1.5,
                 "maximum" => 2,
                 "minItems" => 0,
                 "maxItems" => 3
               })

      for schema <- [
            %{"minLength" => -1},
            %{"maxLength" => 1.0},
            %{"minimum" => "0"},
            %{"maximum" => nil},
            %{"minItems" => "1"},
            %{"maxItems" => -2},
            %{"minLength" => 3, "maxLength" => 2},
            %{"minimum" => 1, "maximum" => 0},
            %{"minItems" => 5, "maxItems" => 4}
          ] do
        assert failure_kind(JSONSchema.admit(schema)) == :invalid_schema_limit, inspect(schema)
      end
    end

    test "rejects malformed properties, items, additionalProperties, and enums" do
      assert failure_kind(JSONSchema.admit(%{"properties" => []})) == :invalid_schema_properties
      assert failure_kind(JSONSchema.admit(%{"properties" => %{"a" => "string"}})) == :invalid_schema_properties
      assert failure_kind(JSONSchema.admit(%{"properties" => %{1 => %{}}})) == :invalid_schema_properties

      assert failure_kind(JSONSchema.admit(%{"items" => [%{"type" => "string"}]})) == :invalid_schema_items

      assert failure_kind(JSONSchema.admit(%{"additionalProperties" => "no"})) == :invalid_additional_properties

      assert failure_kind(JSONSchema.admit(%{"enum" => []})) == :invalid_schema_enum
      assert failure_kind(JSONSchema.admit(%{"enum" => "a"})) == :invalid_schema_enum
      assert failure_kind(JSONSchema.admit(%{"enum" => [{:not, :json}]})) == :schema_not_json
    end

    test "validates nested child schemas and reports the nested failure" do
      assert failure_kind(JSONSchema.admit(%{"properties" => %{"a" => %{"type" => "date"}}})) == :invalid_schema_type
      assert failure_kind(JSONSchema.admit(%{"items" => %{"pattern" => "x"}})) == :unsupported_schema_keyword

      assert failure_kind(JSONSchema.admit(%{"additionalProperties" => %{"minimum" => "1"}})) ==
               :invalid_schema_limit

      assert :ok = JSONSchema.admit(%{"additionalProperties" => %{"type" => "integer"}})
      assert :ok = JSONSchema.admit(%{"additionalProperties" => false, "items" => %{"type" => "string"}})
    end

    test "counts enum values across nested schemas" do
      values = Enum.map(1..200, &"v#{&1}")

      within = %{"properties" => %{"a" => %{"enum" => values}}, "items" => %{"enum" => Enum.take(values, 56)}}
      assert :ok = JSONSchema.admit(within)

      over = %{"properties" => %{"a" => %{"enum" => values}}, "items" => %{"enum" => Enum.take(values, 57)}}
      assert failure_kind(JSONSchema.admit(over)) == :too_many_schema_enum_values
    end
  end

  describe "encode/1" do
    test "encodes keys in canonical sorted order at every depth" do
      schema = %{"type" => "object", "properties" => %{"b" => %{"type" => "string"}, "a" => %{"enum" => [1, 2]}}}

      assert {:ok, ~s({"properties":{"a":{"enum":[1,2]},"b":{"type":"string"}},"type":"object"})} =
               JSONSchema.encode(schema)
    end

    test "returns a validation error for values JSON cannot represent" do
      assert failure_kind(JSONSchema.encode(%{"const" => self()})) == :schema_not_json
    end
  end

  describe "validate/2" do
    test "returns a schema_validation_failed error on mismatch" do
      assert {:error, %Error{category: :validation, details: %{failure_kind: :schema_validation_failed}}} =
               JSONSchema.validate("x", %{"type" => "integer"})
    end

    test "checks every primitive type and type unions" do
      cases = [
        {"null", nil, 0},
        {"boolean", false, "false"},
        {"object", %{}, []},
        {"array", [], %{}},
        {"number", 1.5, "1.5"},
        {"integer", 1, 1.0},
        {"string", "s", :s}
      ]

      for {type, valid, invalid} <- cases do
        assert :ok = JSONSchema.validate(valid, %{"type" => type})
        assert failure_kind(JSONSchema.validate(invalid, %{"type" => type})) == :schema_validation_failed
      end

      assert :ok = JSONSchema.validate(nil, %{"type" => ["string", "null"]})
      assert failure_kind(JSONSchema.validate(1, %{"type" => ["string", "null"]})) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate(1, %{"type" => "unknown"})) == :schema_validation_failed
      assert :ok = JSONSchema.validate({:anything}, %{})
    end

    test "checks enum and const membership" do
      assert :ok = JSONSchema.validate("a", %{"enum" => ["a", "b"]})
      assert failure_kind(JSONSchema.validate("c", %{"enum" => ["a", "b"]})) == :schema_validation_failed
      assert :ok = JSONSchema.validate(3, %{"const" => 3})
      assert failure_kind(JSONSchema.validate(4, %{"const" => 3})) == :schema_validation_failed
    end

    test "checks string length in graphemes and inclusive numeric bounds" do
      schema = %{"type" => "string", "minLength" => 2, "maxLength" => 3}

      assert :ok = JSONSchema.validate("éé", schema)
      assert :ok = JSONSchema.validate("abc", schema)
      assert failure_kind(JSONSchema.validate("a", schema)) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate("abcd", schema)) == :schema_validation_failed

      number = %{"minimum" => 0, "maximum" => 1}
      assert :ok = JSONSchema.validate(0, number)
      assert :ok = JSONSchema.validate(1.0, number)
      assert failure_kind(JSONSchema.validate(-0.1, number)) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate(2, number)) == :schema_validation_failed
    end

    test "checks array length and every item" do
      schema = %{"type" => "array", "minItems" => 1, "maxItems" => 2, "items" => %{"type" => "integer"}}

      assert :ok = JSONSchema.validate([1, 2], schema)
      assert failure_kind(JSONSchema.validate([], schema)) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate([1, 2, 3], schema)) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate([1, "2"], schema)) == :schema_validation_failed
      assert :ok = JSONSchema.validate([1, "2", nil], %{"type" => "array"})
    end

    test "checks required, nested properties, and additionalProperties" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "tags" => %{"type" => "array", "items" => %{"enum" => ["a", "b"]}}
        },
        "required" => ["name"],
        "additionalProperties" => false
      }

      assert :ok = JSONSchema.validate(%{"name" => "n", "tags" => ["a"]}, schema)
      assert failure_kind(JSONSchema.validate(%{"tags" => []}, schema)) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate(%{"name" => 1}, schema)) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate(%{"name" => "n", "tags" => ["c"]}, schema)) == :schema_validation_failed
      assert failure_kind(JSONSchema.validate(%{"name" => "n", "extra" => 1}, schema)) == :schema_validation_failed

      open = Map.delete(schema, "additionalProperties")
      assert :ok = JSONSchema.validate(%{"name" => "n", "extra" => 1}, open)

      typed = Map.put(schema, "additionalProperties", %{"type" => "integer"})
      assert :ok = JSONSchema.validate(%{"name" => "n", "extra" => 1}, typed)
      assert failure_kind(JSONSchema.validate(%{"name" => "n", "extra" => "1"}, typed)) == :schema_validation_failed
    end
  end

  describe "StructuredOutput" do
    @schema %{"type" => "object", "properties" => %{"a" => %{"type" => "string"}}}

    test "rejects non-map, non-keyword attrs and unparseable contracts" do
      assert {:error, %Error{message: "structured_output must be a map or keyword list", details: details}} =
               StructuredOutput.new("schema")

      assert details == %{failure_kind: :structured_output, field: :structured_output}

      assert {:error,
              %Error{message: "invalid structured_output contract", details: %{failure_kind: :invalid_contract}}} =
               StructuredOutput.new(%{schema: @schema})

      assert {:error, %Error{details: %{failure_kind: :invalid_contract}}} =
               StructuredOutput.new(schema_id: "x", schema: @schema, isolation: :writable)
    end

    test "accepts keyword attrs and enforces schema_id and output limit bounds" do
      assert {:ok, %StructuredOutput{schema_id: "a.b-c_1", isolation: :ephemeral_read_only, max_output_bytes: 1}} =
               StructuredOutput.new(schema_id: "a.b-c_1", schema: @schema, max_output_bytes: 1)

      for id <- ["", "-leading", String.duplicate("a", 129)] do
        assert {:error, %Error{details: %{failure_kind: :invalid_schema_id}}} =
                 StructuredOutput.new(schema_id: id, schema: @schema)
      end

      assert {:error, %Error{details: %{failure_kind: :invalid_output_limit}}} =
               StructuredOutput.new(schema_id: "x", schema: @schema, max_output_bytes: 0)
    end

    test "new!/1 returns the struct or raises the validation error" do
      assert %StructuredOutput{schema_id: "x"} = StructuredOutput.new!(schema_id: "x", schema: @schema)

      assert_raise Error, "structured-output schema is not supported", fn ->
        StructuredOutput.new!(schema_id: "x", schema: %{"oneOf" => []})
      end
    end

    test "validate/1 re-checks an already built struct" do
      output = StructuredOutput.new!(schema_id: "x", schema: @schema)

      assert :ok = StructuredOutput.validate(output)

      assert {:error, %Error{details: %{failure_kind: :invalid_schema_id}}} =
               StructuredOutput.validate(%{output | schema_id: "bad id"})

      assert {:error, %Error{details: %{failure_kind: :invalid_output_limit}}} =
               StructuredOutput.validate(%{output | max_output_bytes: 2_000_000})

      assert {:error, %Error{details: %{failure_kind: :unsupported_schema_keyword}}} =
               StructuredOutput.validate(%{output | schema: %{"allOf" => []}})
    end
  end
end
