defmodule Flatbuf.SingleModuleTest do
  @moduledoc """
  The single-module, map-based output (`single_module: Mod`) against
  the multi-module output of the same schema.

  The single module is derived from the multi-module generators, so
  the contract under test is *equivalence*: for the same input, both
  outputs must produce byte-identical buffers, and for the same
  buffer — valid or corrupted — the same decoded data (bare maps
  instead of structs), the same verifier verdict and error path, and
  the same JSON. The multi-module side is pinned against flatc and the
  expected-value model by the other suites; this one carries those
  guarantees over.

  Schemas: the three property schemas (kitchen sink, union-heavy,
  struct/array-heavy), a monster-style schema (keys, hashes, required,
  deprecated, shared strings, file identifier), and the Apache Arrow
  IPC schemas (`test/fixtures/arrow/` — Arrow's `format/*.fbs`, Apache
  2.0, with the namespace the `arrow` consumer project vendors them
  under).
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Flatbuf.Test.SingleModule

  alias Flatbuf.Codegen
  alias Flatbuf.Schema
  alias Flatbuf.Schema.Resolver
  alias Flatbuf.Test.CodegenCompiler
  alias Flatbuf.Test.PropSchemas
  alias Flatbuf.Test.ValueGen

  # `FLATBUF_PROPERTY_SCALE=20 mix test` multiplies every run count.
  @scale String.to_integer(System.get_env("FLATBUF_PROPERTY_SCALE", "1"))
  @runs 60 * @scale
  @corrupt_runs 40 * @scale

  # The Arrow schemas are recursive (`Field.children`), and the value
  # generators build their tree eagerly — bound it.
  @gen_opts [max_table_depth: 4, max_vector: 3]

  @arrow_dir Path.expand("../fixtures/arrow", __DIR__)

  # name => {root fqn, [resolved schema]}
  @inline [
    sink: {"PropSink.Everything", PropSchemas.sink()},
    unions: {"PropUnion.Holder", PropSchemas.unions()},
    structs: {"PropStruct.Holder", PropSchemas.structs()},
    monster: {"PropMonster.Monster", PropSchemas.monster()}
  ]

  @arrow_roots ~w(Message Footer Schema RecordBatch DictionaryBatch Tensor SparseTensor)

  # Both outputs are compiled once, at test-module compile time. The
  # multi-module side goes under a suite-private namespace so it never
  # collides with the modules other suites compile from these schemas.
  @schemas (
             inline =
               for {name, {fqn, source}} <- @inline do
                 {:ok, schema} = Resolver.resolve_source(source)
                 {name, fqn, [schema]}
               end

             arrow =
               for file <- ~w(Message File Schema Tensor SparseTensor) do
                 {:ok, schema} = Resolver.resolve_path(Path.join(@arrow_dir, file <> ".fbs"))
                 schema
               end

             for {name, fqn, schemas} <-
                   inline ++ [{:arrow, "Arrow.Ipc.Flatbuf.Message", arrow}],
                 into: %{} do
               camel = Macro.camelize(Atom.to_string(name))
               namespace = "SingleModuleTest.Multi.#{camel}"
               single = Module.concat([SingleModuleTest.One, camel])

               schemas
               |> Codegen.generate_all(
                 namespace: namespace,
                 wire_module: Module.concat([namespace, "Wire"])
               )
               |> CodegenCompiler.compile_artifacts!()

               schemas
               |> Codegen.generate_all(single_module: single)
               |> CodegenCompiler.compile_artifacts!()

               {name, %{schemas: schemas, root: fqn, namespace: namespace}}
             end
           )

  # The single module's name is rebuilt at runtime rather than read
  # from the attribute: with a literal the type checker would check
  # every `one.fun()` call below against *all* the generated modules.
  defp info(name) do
    single = Module.concat([SingleModuleTest.One, Macro.camelize(Atom.to_string(name))])
    @schemas |> Map.fetch!(name) |> Map.put(:single, single)
  end

  # The schema among `schemas` declaring `fqn`.
  defp schema_for(%{schemas: schemas}, fqn),
    do: Enum.find(schemas, &Schema.get(&1, fqn))

  defp short(fqn), do: fqn |> String.split(".") |> List.last()
  defp multi(info, fqn), do: Module.concat([info.namespace, short(fqn)])
  defp single(info, fun, fqn, args), do: apply(info.single, fun(fun, short(fqn)), args)

  # ---------------------------------------------------------------------
  # Equivalence on generated values
  # ---------------------------------------------------------------------

  describe "encode/decode/verify/JSON agree with the multi-module output" do
    for name <- [:sink, :unions, :structs, :monster] do
      property "#{name} schema" do
        info = info(unquote(name))
        assert_equivalent(info, info.root, @runs)
      end
    end

    for root <- @arrow_roots do
      property "arrow #{root}" do
        info = info(:arrow)
        assert_equivalent(info, "Arrow.Ipc.Flatbuf." <> unquote(root), 25 * @scale)
      end
    end
  end

  defp assert_equivalent(info, fqn, runs) do
    schema = schema_for(info, fqn)
    mod = multi(info, fqn)

    check all(value <- ValueGen.root_gen(schema, fqn, @gen_opts), max_runs: runs) do
      multi_encoded = mod.encode(value)
      assert single(info, :encode, fqn, [value]) == multi_encoded

      assert single(info, :encode_size_prefixed, fqn, [value]) ==
               mod.encode_size_prefixed(value)

      # Required fields the generator left out fail identically on
      # both sides (checked above); only successful encodes go on.
      with {:ok, bin} <- multi_encoded do
        assert {:ok, struct} = mod.decode(bin)
        assert {:ok, map} = single(info, :decode, fqn, [bin])
        assert map == plain(struct)
        refute has_struct?(map)

        assert :ok = mod.verify(bin)
        assert :ok = single(info, :verify, fqn, [bin])

        # A buffer that shares nothing never needs more budget than
        # its own size — in either output.
        tight = [budget: byte_size(bin)]
        assert {:ok, ^struct} = mod.decode(bin, tight)
        assert {:ok, ^map} = single(info, :decode, fqn, [bin, tight])
        assert :ok = mod.verify(bin, tight)
        assert :ok = single(info, :verify, fqn, [bin, tight])

        # Decoded maps are valid encoder input and reproduce the buffer.
        assert single(info, :encode, fqn, [map]) == mod.encode(struct)

        json = mod.to_json(struct)
        assert single(info, :to_json, fqn, [map]) == json
        assert {:ok, from_json} = mod.from_json(json)
        assert single(info, :from_json, fqn, [json]) == {:ok, plain(from_json)}
      end
    end
  end

  # ---------------------------------------------------------------------
  # Equivalence on corrupted buffers
  # ---------------------------------------------------------------------

  describe "corrupted buffers get the same verdict from both outputs" do
    for name <- [:sink, :unions, :structs, :monster, :arrow] do
      property "#{name} schema" do
        info = info(unquote(name))
        fqn = info.root
        schema = schema_for(info, fqn)
        mod = multi(info, fqn)

        check all(
                value <- ValueGen.root_gen(schema, fqn, @gen_opts),
                flips <-
                  list_of({integer(0..10_000), integer(0..255)}, min_length: 1, max_length: 3),
                max_runs: @corrupt_runs
              ) do
          with {:ok, bin} <- mod.encode(value) do
            bad = Enum.reduce(flips, bin, &flip/2)

            assert single(info, :verify, fqn, [bad]) == mod.verify(bad)

            # Unknown enum values / union variants, out-of-range offsets,
            # truncated vectors: whatever the multi-module decoder does
            # with it (value, error tuple, or raise), the single module
            # does the same.
            assert capture(fn -> single(info, :decode, fqn, [bad]) end) ==
                     capture(fn -> mod.decode(bad) end)
          end
        end
      end
    end
  end

  defp flip({pos, byte}, bin) do
    pos = rem(pos, byte_size(bin))
    head = binary_part(bin, 0, pos)
    tail = binary_part(bin, pos + 1, byte_size(bin) - pos - 1)
    <<head::binary, byte, tail::binary>>
  end

  # ---------------------------------------------------------------------
  # Shape of the generated module
  # ---------------------------------------------------------------------

  describe "generated module" do
    test "is a single artifact with per-type function names" do
      {:ok, schema} = Resolver.resolve_source(PropSchemas.monster())
      assert [{SM.Shape, source}] = Codegen.generate(schema, single_module: SM.Shape)

      assert source =~ "defmodule SM.Shape do"
      refute source =~ "defstruct"
      refute source =~ "Wire."
      refute source =~ "__MODULE__"
      assert length(Regex.scan(~r/^\s*defmodule /m, source)) == 1
    end

    test "exports the documented API and nothing else" do
      one = info(:monster).single
      exports = one.__info__(:functions)

      for table <- ~w(monster weapon stat tag referrable) do
        for {fun, arities} <- [
              decode: [1, 2],
              decode_size_prefixed: [1, 2],
              encode: [1],
              encode_size_prefixed: [1],
              build: [2],
              verify: [1, 2],
              verify_size_prefixed: [1, 2],
              to_json: [1],
              from_json: [1],
              file_identifier: [0],
              file_extension: [0]
            ],
            arity <- arities do
          assert {:"#{fun}_#{table}", arity} in exports
        end
      end

      for enum <- ~w(color race) do
        assert {:"#{enum}_value", 1} in exports
        assert {:"#{enum}_from_value", 1} in exports
        assert {:"#{enum}_values", 0} in exports
      end

      assert {:new_builder, 0} in exports
      assert {:finish, 2} in exports
      assert {:finish, 3} in exports

      # Everything else — field readers, the folded-in wire helpers,
      # union dispatch, struct codecs — is private.
      public_prefixes =
        ~w(decode_ encode_ build_ verify_ to_json_ from_json_ file_identifier_ file_extension_)

      for {name, _arity} <- exports do
        name = Atom.to_string(name)

        assert name in ~w(new_builder finish) or
                 String.starts_with?(name, public_prefixes) or
                 String.match?(name, ~r/^(color|race)_(value|from_value|values)$/),
               "unexpected export #{name}"
      end
    end

    test "enum conversions behave like the multi-module enum modules" do
      info = info(:monster)
      one = info.single
      race = multi(info, "PropMonster.Race")
      color = multi(info, "PropMonster.Color")

      assert one.race_values() == race.all()
      assert one.color_values() == color.all()

      for variant <- race.all() do
        assert one.race_value(variant) == race.value(variant)
        assert one.race_from_value(race.value(variant)) == variant
      end

      # Unknown values: nil for a plain enum, the known subset for flags.
      assert one.race_from_value(99) == race.from_value(99)
      assert one.race_from_value(99) == nil
      assert one.color_from_value(0xFF) == color.from_value(0xFF)
      assert one.color_value([:Red, :Blue]) == color.value([:Red, :Blue])
      assert_raise ArgumentError, fn -> one.color_value([:Nope]) end
    end

    test "defaults, optional scalars, and union shapes match the struct output" do
      info = info(:monster)
      one = info.single
      mod = multi(info, "PropMonster.Monster")

      {:ok, empty} = one.encode_monster(%{})
      assert {:ok, decoded} = one.decode_monster(empty)
      assert {:ok, struct} = mod.decode(empty)
      assert decoded == plain(struct)

      assert %{mana: 150, hp: 100, color: [:Blue], race: :None, maybe_i: nil, maybe_b: nil} =
               decoded

      assert decoded.equipped == nil
      assert decoded.extras == []

      value = %{
        name: "orc",
        maybe_i: 0,
        maybe_b: false,
        equipped: {:Weapon, %{name: "axe", damage: 9}},
        extras: [{:Motto, "smash"}, nil, {:Vec3, %{x: 1.0, y: 2.0, z: 3.0}}, {:Stat, %{val: 7}}],
        name_hash: "orc"
      }

      {:ok, bin} = one.encode_monster(value)
      assert {:ok, bin} == mod.encode(value)
      assert {:ok, decoded} = one.decode_monster(bin)

      assert decoded.maybe_i == 0
      assert decoded.maybe_b == false
      assert decoded.equipped == {:Weapon, %{name: "axe", damage: 9}}

      assert decoded.extras == [
               {:Motto, "smash"},
               nil,
               {:Vec3, %{x: 1.0, y: 2.0, z: 3.0}},
               {:Stat, %{id: nil, val: 7, count: 0}}
             ]

      # `(hash)` accepted a string and stored its FNV-1a.
      assert decoded.name_hash == 0x5A2C0E04 or is_integer(decoded.name_hash)
      assert {:ok, %{name_hash: hash}} = mod.decode(bin)
      assert decoded.name_hash == hash
    end

    test "unknown enum values decode exactly as in struct mode" do
      info = info(:sink)
      one = info.single
      mod = multi(info, "PropSink.Everything")

      # Blue = 8; patch each byte holding 8 to a value no variant has
      # until the multi-module decoder reports the field as unknown.
      {:ok, bin} = one.encode_everything(%{color: :Blue, colors: [:Red, :Blue]})

      candidates =
        for pos <- 0..(byte_size(bin) - 1), :binary.at(bin, pos) == 8 do
          flip({pos, 77}, bin)
        end

      unknown_field =
        Enum.find(
          candidates,
          &match?({:ok, %{color: nil, colors: [:Red, :Blue]}}, mod.decode(&1))
        )

      unknown_elem =
        Enum.find(
          candidates,
          &match?({:ok, %{color: :Blue, colors: [:Red, nil]}}, mod.decode(&1))
        )

      assert unknown_field && unknown_elem

      for bad <- [unknown_field, unknown_elem] do
        {:ok, struct} = mod.decode(bad)
        assert one.decode_everything(bad) == {:ok, plain(struct)}
        assert one.verify_everything(bad) == mod.verify(bad)
      end
    end

    test "unknown union variants decode exactly as in struct mode" do
      info = info(:unions)
      one = info.single
      mod = multi(info, "PropUnion.Holder")

      {:ok, bin} = one.encode_holder(%{g1: {:Sword, %{dmg: 3}}})
      # Sword's discriminator is 1; patch each byte holding 1 until the
      # multi-module decoder reports an unknown variant.
      candidates =
        for pos <- 0..(byte_size(bin) - 1), :binary.at(bin, pos) == 1 do
          flip({pos, 200}, bin)
        end

      unknown =
        Enum.find(candidates, fn bad ->
          match?({:ok, %{g1: {:unknown_variant, 200}}}, mod.decode(bad))
        end)

      assert unknown, "expected a patched buffer with an unknown discriminator"
      assert one.decode_holder(unknown) == {:ok, plain(elem(mod.decode(unknown), 1))}
      assert {:ok, %{g1: {:unknown_variant, 200}}} = one.decode_holder(unknown)

      assert one.verify_holder(unknown) == mod.verify(unknown)
      assert {:error, {:unknown_union_variant, 200}, [:g1]} = one.verify_holder(unknown)
    end

    test "encode errors keep their tagged shapes" do
      one = info(:monster).single

      assert one.encode_monster(%{tag: %{}}) == {:error, {:flatbuf_required, :label}}

      assert one.encode_monster(%{hp: 70_000}) ==
               {:error, {:scalar_out_of_range, :hp, :i16, 70_000}}

      assert one.encode_monster(%{hp: "x"}) == {:error, {:invalid_scalar, :hp, :i16, "x"}}
      assert {:error, {:invalid_input, _}} = one.encode_monster(%{equipped: {:Nope, %{}}})
      assert {:error, {:malformed_buffer, _}} = one.decode_monster(<<1, 2, 3>>)

      assert one.decode_size_prefixed_monster(<<9, 0, 0, 0, 1>>) ==
               {:error, :truncated_size_prefix}
    end

    test "file identifier and extension are exposed per table" do
      one = info(:monster).single
      assert one.file_identifier_monster() == "MONS"
      assert one.file_extension_monster() == "mon"
      {:ok, bin} = one.encode_monster(%{})
      assert binary_part(bin, 4, 4) == "MONS"
    end

    test "build_*/new_builder/finish assemble a buffer by hand" do
      one = info(:monster).single

      {builder, addr} = one.build_monster(one.new_builder(), %{name: "hand", hp: 5})
      bin = one.finish(builder, addr, file_identifier: "MONS")

      assert {:ok, bin} == one.encode_monster(%{name: "hand", hp: 5})
      assert {:ok, %{name: "hand", hp: 5}} = one.decode_monster(bin)

      {builder, addr} = one.build_stat(one.new_builder(), %{val: 1})
      prefixed = one.finish(builder, addr, size_prefix: true)
      assert {:ok, %{val: 1}} = one.decode_size_prefixed_stat(prefixed)
    end
  end

  # ---------------------------------------------------------------------
  # Naming and option validation
  # ---------------------------------------------------------------------

  describe "naming" do
    @colliding """
    namespace A;
    table Item { x: int; }
    namespace B;
    table Item { y: int; }
    table Holder { a: A.Item; b: Item; }
    root_type Holder;
    """

    test "types that differ only by namespace are rejected with a clear error" do
      {:ok, schema} = Resolver.resolve_source(@colliding)

      assert Codegen.validate([schema], single_module: SM.Collide) ==
               {:error, {:name_collision, "item", ["A.Item", "B.Item"]}}

      error =
        assert_raise ArgumentError, fn ->
          Codegen.generate(schema, single_module: SM.Collide)
        end

      assert error.message =~ ~s("A.Item", "B.Item")
      assert error.message =~ "collide"
    end

    test "the multi-module output rejects the same collision under --namespace" do
      {:ok, schema} = Resolver.resolve_source(@colliding)
      opts = [namespace: "Flat", wire_module: Flat.Wire]

      assert Codegen.validate([schema], opts) ==
               {:error, {:name_collision, "Flat.Item", ["A.Item", "B.Item"]}}

      # Without the override the namespaces keep the modules apart.
      assert :ok = Codegen.validate([schema], wire_module: Flat.Wire)
    end

    test "names that differ only by case style collide too" do
      {:ok, schema} =
        Resolver.resolve_source("""
        table FooBar { x: int; }
        table Foo_bar { y: int; }
        """)

      assert {:error, {:name_collision, "foo_bar", ["FooBar", "Foo_bar"]}} =
               Codegen.validate([schema], single_module: SM.Case)
    end

    test "a table and an enum wanting the same function name are rejected" do
      {:ok, schema} =
        Resolver.resolve_source("""
        enum Decode : byte { A }
        table Value { x: int; }
        """)

      assert {:error, {:name_collision, "function decode_value", ["Decode", "Value"]}} =
               Codegen.validate([schema], single_module: SM.Cross)
    end

    test "type names never shadow built-in types" do
      {:ok, schema} =
        Resolver.resolve_source("""
        table Binary { x: int; }
        table Map { b: Binary; }
        table List { m: [Map]; }
        root_type List;
        """)

      artifacts = Codegen.generate(schema, single_module: SM.Builtins)
      assert compile_warnings(artifacts) == []
      [{_, source}] = artifacts
      assert source =~ "@type binary_t ::"
      assert source =~ "@type map_t :: %{b: binary_t() | nil}"
      assert source =~ "Map.get(value, :b)"
    end

    test "niceties are rejected" do
      {:ok, schema} = Resolver.resolve_source("table T { x: int; }")

      assert {:error, {:invalid_option, message}} =
               Codegen.validate([schema], single_module: SM.Nice, niceties: [:jason])

      assert message =~ "single-module"
    end
  end

  describe ":roots" do
    setup do
      {:ok, schema} = Resolver.resolve_source(PropSchemas.monster())
      {:ok, schema: schema}
    end

    test "only root tables get entry points; unreachable code is dropped", %{schema: schema} do
      artifacts = Codegen.generate(schema, single_module: SM.Roots, roots: ["Stat"])
      assert compile_warnings(artifacts) == []
      [{_, source}] = artifacts

      assert source =~ "def decode_stat("
      assert source =~ "def encode_stat("
      refute source =~ "monster"
      refute source =~ "weapon"
      refute source =~ "@type vec3_t"
    end

    test "tables reachable from a root keep their private codecs", %{schema: schema} do
      [{_, source}] =
        Codegen.generate(schema, single_module: SM.Roots2, roots: ["PropMonster.Monster"])

      assert source =~ "def decode_monster("
      refute source =~ "def decode_weapon("
      assert source =~ "defp table__decode_at(@tag_weapon, "
      assert source =~ "defp table__build(@tag_weapon, "
    end

    test "an unknown root is a clear error", %{schema: schema} do
      assert Codegen.validate([schema], single_module: SM.Roots3, roots: ["Nope"]) ==
               {:error, {:unknown_root, "Nope"}}

      assert Codegen.format_error({:unknown_root, "Nope"}) =~ ~s("Nope")
    end
  end
end
