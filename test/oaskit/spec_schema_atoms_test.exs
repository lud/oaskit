defmodule Oaskit.SpecSchemaAtomsTest do
  use ExUnit.Case, async: true

  defmodule DataModule do
    def json_schema do
      %{title: "DataModule", type: :string}
    end
  end

  defmodule PropModule do
    def json_schema do
      %{title: "PropModule", type: :integer}
    end
  end

  defmodule ListedModule do
    def json_schema do
      %{title: "ListedModule", type: :boolean}
    end
  end

  defmodule SomeStruct do
    defstruct [:field]

    defimpl JSV.Normalizer.Normalize do
      def normalize(struct) do
        Map.from_struct(struct)
      end
    end
  end

  defmodule NestedR do
    def json_schema do
      %{title: "T", who: "R"}
    end
  end

  defmodule NestedP do
    def json_schema do
      %{title: "P", properties: %{c: NestedR}}
    end
  end

  defmodule NestedQ do
    def json_schema do
      %{title: "T", who: "Q"}
    end
  end

  defmodule PlaceListedModule do
    def json_schema do
      %{properties: %{p: PropModule}, enum: [DataModule]}
    end
  end

  defmodule PlaceNestedModule do
    def json_schema do
      %{title: "PlaceNested", properties: %{p: PropModule}, enum: [DataModule]}
    end
  end

  @data_string "Elixir.Oaskit.SpecSchemaAtomsTest.DataModule"
  @listed_string "Elixir.Oaskit.SpecSchemaAtomsTest.ListedModule"
  @prop_ref %{"$ref" => "#/components/schemas/PropModule"}
  @prop_normal %{"title" => "PropModule", "type" => "integer"}

  defp base(overrides) do
    Map.merge(
      %{"openapi" => "3.1.1", "info" => %{"title" => "schema_atoms", "version" => "0"}},
      overrides
    )
  end

  defp operation(overrides) do
    Map.merge(
      %{
        "operationId" => "op1",
        "responses" => %{"200" => %{"description" => "resp"}}
      },
      overrides
    )
  end

  defp media_schema_spec(schema, extra \\ %{}) do
    pathitem = %{
      "post" =>
        operation(%{
          "requestBody" => %{"content" => %{"application/json" => %{"schema" => schema}}}
        })
    }

    base(Map.merge(%{"paths" => %{"/p1" => pathitem}}, extra))
  end

  defp normalize_media_schema(schema, extra \\ %{}) do
    normal = Oaskit.normalize_spec!(media_schema_spec(schema, extra))

    {get_in(normal, [
       "paths",
       "/p1",
       "post",
       "requestBody",
       "content",
       "application/json",
       "schema"
     ]), components_schemas(normal)}
  end

  defp components_schemas(normal) do
    get_in(normal, ["components", "schemas"])
  end

  describe "normalizing a schema module in data, never used in a schema position" do
    test "in the items of enum, becomes the string and is not collected" do
      assert {%{"type" => "string", "enum" => [@data_string, "other"]}, %{}} ==
               normalize_media_schema(%{type: :string, enum: [DataModule, "other"]})
    end

    test "in the items of required, becomes the string and is not collected" do
      assert {%{"type" => "object", "required" => [@data_string]}, %{}} ==
               normalize_media_schema(%{type: :object, required: [DataModule]})
    end

    test "as the value of format, becomes the string and is not collected" do
      assert {%{"type" => "string", "format" => @data_string}, %{}} ==
               normalize_media_schema(%{type: :string, format: DataModule})
    end

    test "as the value of const, becomes the string and is not collected" do
      assert {%{"const" => @data_string}, %{}} ==
               normalize_media_schema(%{const: DataModule})
    end

    test "nested in a map under default, becomes the string and is not collected" do
      assert {%{"default" => %{"a" => @data_string}}, %{}} ==
               normalize_media_schema(%{default: %{a: DataModule}})
    end

    test "in a field of a struct in examples, becomes the string and is not collected" do
      assert {%{"examples" => [%{"field" => @data_string}]}, %{}} ==
               normalize_media_schema(%{examples: [%SomeStruct{field: DataModule}]})
    end
  end

  describe "normalizing a schema module listed in components.schemas" do
    test "in the items of an enum in a media type schema, stays a string and is collected once" do
      assert {%{"enum" => [@listed_string]},
              %{"Listed" => %{"title" => "ListedModule", "type" => "boolean"}}} ==
               normalize_media_schema(%{enum: [ListedModule]}, %{
                 "components" => %{"schemas" => %{"Listed" => ListedModule}}
               })
    end
  end

  describe "normalizing atoms in data positions outside JSV's common atoms" do
    test "makes no call to Code.ensure_compiled/1 with any of them" do
      spec =
        media_schema_spec(%{
          type: :object,
          required: [:some_prop, :other_prop],
          properties: %{some_prop: %{enum: [DataModule]}}
        })

      watched = [:some_prop, :other_prop, DataModule]

      compiled_args = traced_ensure_compiled_args(fn -> Oaskit.normalize_spec!(spec) end)

      assert [] == Enum.filter(compiled_args, &(&1 in watched))
    end
  end

  defp traced_ensure_compiled_args(fun) do
    tracer = spawn_link(fn -> trace_collector([]) end)
    session = :trace.session_create(__MODULE__, tracer, [])

    try do
      1 = :trace.function(session, {Code, :ensure_compiled, 1}, true, [:global])
      1 = :trace.process(session, self(), true, [:call])
      fun.()
      ref = :erlang.trace_delivered(self())

      receive do
        {:trace_delivered, _, ^ref} -> :ok
      end
    after
      :trace.session_destroy(session)
    end

    send(tracer, {:get_traced_args, self()})

    receive do
      {:traced_args, args} -> args
    end
  end

  defp trace_collector(acc) do
    receive do
      {:trace, _, :call, {Code, :ensure_compiled, [arg]}} -> trace_collector([arg | acc])
      {:get_traced_args, from} -> send(from, {:traced_args, acc})
    end
  end

  describe "normalizing a schema module in a schema position" do
    test "as a property named like a data keyword, is collected and becomes a $ref" do
      assert {%{"properties" => %{"enum" => @prop_ref}}, %{"PropModule" => @prop_normal}} ==
               normalize_media_schema(%{properties: %{enum: PropModule}})
    end

    test "in the items of anyOf, is collected and becomes a $ref" do
      assert {%{"anyOf" => [@prop_ref]}, %{"PropModule" => @prop_normal}} ==
               normalize_media_schema(%{anyOf: [PropModule]})
    end

    test "an atom that is not a schema module, under a keyword that is not a data keyword, becomes a string" do
      assert {%{"discriminator" => %{"propertyName" => "kind"}}, %{}} ==
               normalize_media_schema(%{discriminator: %{propertyName: :kind}})
    end

    test "under required with a non-list value, is collected and becomes a $ref" do
      assert {%{"required" => @prop_ref}, %{"PropModule" => @prop_normal}} ==
               normalize_media_schema(%{required: PropModule})
    end

    test "two schema modules with the same title, one nested in an earlier sibling, are named depth-first" do
      assert {%{
                "properties" => %{
                  "a" => %{"$ref" => "#/components/schemas/P"},
                  "b" => %{"$ref" => "#/components/schemas/T_1"}
                }
              },
              %{
                "P" => %{
                  "title" => "P",
                  "properties" => %{"c" => %{"$ref" => "#/components/schemas/T"}}
                },
                "T" => %{"title" => "T", "who" => "R"},
                "T_1" => %{"title" => "T", "who" => "Q"}
              }} ==
               normalize_media_schema(%{properties: %{a: NestedP, b: NestedQ}})
    end
  end

  describe "normalizing a JSV.Schema struct schema" do
    test "the enum item is the string, the property is a $ref" do
      schema = %JSV.Schema{enum: [DataModule], properties: %{p: PropModule}}

      assert {%{"enum" => [@data_string], "properties" => %{"p" => @prop_ref}},
              %{"PropModule" => @prop_normal}} ==
               normalize_media_schema(schema)
    end
  end

  describe "each place a schema is normalized starts in the schema position" do
    defp place_schema do
      %{properties: %{p: PropModule}, enum: [DataModule]}
    end

    defp place_normal do
      %{"properties" => %{"p" => @prop_ref}, "enum" => [@data_string]}
    end

    test "the schema of a media type" do
      assert {place_normal(), %{"PropModule" => @prop_normal}} ==
               normalize_media_schema(place_schema())
    end

    test "the schema of a parameter" do
      spec =
        base(%{
          "paths" => %{
            "/p1" => %{
              "get" =>
                operation(%{
                  "parameters" => [%{"name" => "q", "in" => "query", "schema" => place_schema()}]
                })
            }
          }
        })

      normal = Oaskit.normalize_spec!(spec)

      assert [%{"schema" => schema}] = normal["paths"]["/p1"]["get"]["parameters"]
      assert place_normal() == schema
      assert %{"PropModule" => @prop_normal} == components_schemas(normal)
    end

    test "the schema of a header" do
      spec =
        base(%{
          "paths" => %{
            "/p1" => %{
              "get" =>
                operation(%{
                  "responses" => %{
                    "200" => %{
                      "description" => "resp",
                      "headers" => %{"x-some-header" => %{"schema" => place_schema()}}
                    }
                  }
                })
            }
          }
        })

      normal = Oaskit.normalize_spec!(spec)

      assert place_normal() ==
               get_in(normal, [
                 "paths",
                 "/p1",
                 "get",
                 "responses",
                 "200",
                 "headers",
                 "x-some-header",
                 "schema"
               ])

      assert %{"PropModule" => @prop_normal} == components_schemas(normal)
    end

    test "a raw map schema in components.schemas" do
      normal =
        Oaskit.normalize_spec!(
          base(%{"paths" => %{}, "components" => %{"schemas" => %{"Raw" => place_schema()}}})
        )

      assert %{"Raw" => place_normal(), "PropModule" => @prop_normal} ==
               components_schemas(normal)
    end

    test "a schema module listed directly in components.schemas" do
      normal =
        Oaskit.normalize_spec!(
          base(%{
            "paths" => %{},
            "components" => %{"schemas" => %{"Listed" => PlaceListedModule}}
          })
        )

      assert %{"Listed" => place_normal(), "PropModule" => @prop_normal} ==
               components_schemas(normal)
    end

    test "a schema module collected from a nested position" do
      assert {%{"properties" => %{"n" => %{"$ref" => "#/components/schemas/PlaceNested"}}},
              %{
                "PlaceNested" => Map.put(place_normal(), "title", "PlaceNested"),
                "PropModule" => @prop_normal
              }} ==
               normalize_media_schema(%{properties: %{n: PlaceNestedModule}})
    end
  end
end
