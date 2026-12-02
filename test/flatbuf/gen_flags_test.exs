defmodule Flatbuf.GenFlagsTest do
  @moduledoc """
  The generation flags that trim the output (`json: false`,
  `verify: false`, `accessors: false`, `moduledoc: false`) and the
  automatic omission of Wire helpers nothing references.

  Two things are checked for every combination, in both output shapes:
  the generated code compiles without a single warning (what
  `mix compile --warnings-as-errors` demands of a consumer), and what
  was switched off is really gone — functions *and* the Wire helpers
  that only they used.
  """

  use ExUnit.Case, async: true

  import Flatbuf.Test.SingleModule, only: [compile_warnings: 1]

  alias Flatbuf.Codegen
  alias Flatbuf.Schema.Resolver
  alias Flatbuf.Test.PropSchemas

  @arrow_dir Path.expand("../fixtures/arrow", __DIR__)

  @hash_free """
  namespace Plain;
  enum Kind : byte { A, B }
  struct P { x: int; y: int; }
  table Leaf { p: P; kind: Kind; }
  union U { Leaf, P, S: string }
  table Root { leaf: Leaf; u: U; us: [U]; names: [string]; leaves: [Leaf]; }
  root_type Root;
  """

  defp schemas(:monster), do: [resolve!(PropSchemas.monster())]
  defp schemas(:sink), do: [resolve!(PropSchemas.sink())]
  defp schemas(:unions), do: [resolve!(PropSchemas.unions())]
  defp schemas(:structs), do: [resolve!(PropSchemas.structs())]
  defp schemas(:plain), do: [resolve!(@hash_free)]
  defp schemas(:empty), do: [resolve!("table Nothing {}")]

  defp schemas(:arrow) do
    for file <- ~w(Message File Schema Tensor SparseTensor) do
      {:ok, schema} = Resolver.resolve_path(Path.join(@arrow_dir, file <> ".fbs"))
      schema
    end
  end

  defp resolve!(source) do
    {:ok, schema} = Resolver.resolve_source(source)
    schema
  end

  # Unique module roots per case so concurrently compiled variants of
  # one schema never redefine each other's modules.
  defp unique(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  defp multi(name, flags) do
    root = unique("GenFlagsMulti")
    opts = [namespace: root, wire_module: Module.concat([root, "Wire"])] ++ flags
    Codegen.generate_all(schemas(name), opts)
  end

  defp single(name, flags) do
    module = Module.concat([unique("GenFlagsSingle"), "Fb"])
    Codegen.generate_all(schemas(name), [single_module: module] ++ flags)
  end

  defp source(artifacts), do: Enum.map_join(artifacts, "\n", &elem(&1, 1))

  defp wire_source(artifacts) do
    {_mod, source} =
      Enum.find(artifacts, fn {mod, _} -> List.last(Module.split(mod)) == "Wire" end)

    source
  end

  # json × verify × accessors exhaustively; `moduledoc` only changes one
  # attribute per module, so it rides along instead of doubling the
  # matrix (each case is a full compile).
  @combos (for json <- [true, false], verify <- [true, false], accessors <- [true, false] do
             [json: json, verify: verify, accessors: accessors, moduledoc: json == verify]
           end)

  describe "multi-module output compiles warning-free" do
    for name <- [:monster, :plain, :unions, :structs, :empty], flags <- @combos do
      test "#{name} #{inspect(flags)}" do
        assert compile_warnings(multi(unquote(name), unquote(flags))) == []
      end
    end

    for flags <- [
          [],
          [json: false],
          [json: false, verify: false, accessors: false, moduledoc: false]
        ] do
      test "arrow #{inspect(flags)}" do
        assert compile_warnings(multi(:arrow, unquote(flags))) == []
      end
    end

    test "with niceties" do
      assert compile_warnings(multi(:sink, niceties: [:jason], json: false, verify: false)) == []
    end
  end

  describe "single-module output compiles warning-free" do
    # `accessors` has no effect in this mode; vary the rest.
    for name <- [:monster, :plain, :sink, :unions, :structs, :empty],
        flags <- @combos,
        flags[:accessors] do
      flags = Keyword.delete(flags, :accessors)

      test "#{name} #{inspect(flags)}" do
        assert compile_warnings(single(unquote(name), unquote(flags))) == []
      end
    end

    test "arrow, everything on" do
      assert compile_warnings(single(:arrow, [])) == []
    end

    test "arrow, the embedded configuration" do
      flags = [json: false, moduledoc: false, roots: ~w(Message Footer)]
      assert compile_warnings(single(:arrow, flags)) == []
      assert compile_warnings(single(:arrow, [verify: false] ++ flags)) == []
    end

    # The hand-written oracle fixtures cover corners the property
    # schemas do not (keys, nested flatbuffers, force_align, shared
    # strings, …). A private function left without a caller, or a
    # clause the type checker can prove dead, would surface here.
    for path <- Path.wildcard(Path.expand("../fixtures/encode_oracle/*.fbs", __DIR__)),
        flags <- [[], [json: false, verify: false]] do
      test "#{Path.basename(path)} #{inspect(flags)}" do
        {:ok, schema} = Resolver.resolve_path(unquote(path))
        module = Module.concat([unique("GenFlagsOracle"), "Fb"])
        artifacts = Codegen.generate(schema, [single_module: module] ++ unquote(flags))
        assert compile_warnings(artifacts) == []
      end
    end

    test "every single table as the only root" do
      [schema] = schemas(:monster)

      for table <- Flatbuf.Schema.tables(schema), flags <- [[], [json: false, verify: false]] do
        artifacts = single(:monster, [roots: [table.name]] ++ flags)
        assert compile_warnings(artifacts) == [], "root #{table.name} #{inspect(flags)}"
      end
    end
  end

  # Every helper in the single module is private, so dialyzer checks
  # each against the calls the schema actually makes: a clause for a
  # scalar kind, hash, or error shape this schema never produces is
  # reported as dead in the consumer's build. Each schema below uses a
  # different subset of the features.
  describe "single-module output is dialyzer-clean" do
    for name <- [:plain, :monster, :sink, :unions, :structs, :empty] do
      @tag :dialyzer
      @tag timeout: 600_000
      test "#{name}, everything on" do
        assert Flatbuf.Test.Dialyzer.warnings(single(unquote(name), [])) == []
      end
    end

    @tag :dialyzer
    @tag timeout: 600_000
    test "the smallest configuration" do
      flags = [json: false, verify: false, moduledoc: false]
      assert Flatbuf.Test.Dialyzer.warnings(single(:monster, flags)) == []
    end
  end

  describe "json: false" do
    test "drops the JSON API and its helpers" do
      for artifacts <- [multi(:monster, json: false), single(:monster, json: false)] do
        source = source(artifacts)
        refute source =~ "json"
        refute source =~ "JSON"
      end

      assert source(multi(:monster, [])) =~ "def to_json("
      assert source(single(:monster, [])) =~ "def to_json_monster("
    end
  end

  describe "verify: false" do
    test "drops the verifier and the Wire primitives behind it" do
      for artifacts <- [multi(:monster, verify: false), single(:monster, verify: false)] do
        source = source(artifacts)
        refute source =~ ~r/verify\w*[(\/]/
        refute source =~ "__verify"
      end

      assert wire_source(multi(:monster, [])) =~ "def verify_table_header("
      assert source(single(:monster, [])) =~ "defp wire_verify_table_header("
    end

    test "the decode limits stay" do
      source = source(multi(:monster, verify: false))
      assert source =~ "def charge_table("
      assert source =~ ":budget_exceeded"
      assert source(single(:monster, verify: false)) =~ "defp wire_charge_table("
    end
  end

  describe "hash helpers" do
    test "are emitted only when a field uses the hash attribute" do
      assert wire_source(multi(:monster, [])) =~ "def fnv1a_32("
      assert source(multi(:monster, [])) =~ "Wire.maybe_hash("

      refute source(multi(:plain, [])) =~ "fnv"
      refute source(multi(:plain, [])) =~ "maybe_hash"
      refute source(multi(:arrow, json: false)) =~ "fnv"

      # The single module gets one helper per algorithm in use.
      monster = source(single(:monster, []))
      assert monster =~ "defp wire_maybe_fnv1a_32("
      refute monster =~ "fnv1_64"
      refute source(single(:plain, [])) =~ "fnv"
    end

    test "are sized for the whole run, not the first schema" do
      # `plain` has no hash fields, `monster` does; the shared Wire
      # module must serve both whichever comes first.
      for schemas <- [
            schemas(:plain) ++ schemas(:monster),
            schemas(:monster) ++ schemas(:plain)
          ] do
        root = unique("GenFlagsMix")
        artifacts = Codegen.generate_all(schemas, wire_module: Module.concat([root, "Wire"]))
        assert wire_source(artifacts) =~ "def maybe_hash("
        assert compile_warnings(artifacts) == []
      end
    end
  end

  describe "accessors: false" do
    test "makes field readers private and drops the position-level API" do
      on = source(multi(:monster, []))
      off = source(multi(:monster, accessors: false))

      assert on =~ "def decode_field_hp(buf, pos)"
      assert on =~ "def find_refs_by_id("
      assert on =~ "def binary_search_offset_vector("
      assert on =~ "def __key_at__("

      refute off =~ "def decode_field_"
      assert off =~ "defp decode_field_hp(buf, pos)"
      refute off =~ "find_refs_by_id"
      refute off =~ "binary_search"
      refute off =~ "__key_at__"
      # `decode_at/3` stays: it is how a nested table is read by hand.
      assert off =~ "def decode_at(buf, pos, opts \\\\ [])"
    end

    test "the binary search is only emitted for schemas with keyed vectors" do
      refute source(multi(:plain, [])) =~ "binary_search"
    end
  end

  describe "moduledoc: false" do
    test "puts @moduledoc false on every generated module" do
      for artifacts <- [multi(:monster, moduledoc: false), single(:monster, moduledoc: false)],
          {module, source} <- artifacts do
        modules = Regex.scan(~r/^\s*defmodule /m, source)
        hidden = Regex.scan(~r/^\s*@moduledoc false$/m, source)
        assert length(modules) == length(hidden), "#{inspect(module)} has a visible moduledoc"
        refute source =~ ~r/@moduledoc "/
        refute source =~ ~r/@moduledoc """/
      end
    end

    test "the default keeps descriptive moduledocs" do
      source = source(multi(:monster, []))

      assert source =~
               ~s(@moduledoc "Generated from FlatBuffers table PropMonster.Monster. Do not edit.")

      assert source =~ "Generated from FlatBuffers bit_flags enum PropMonster.Color. Do not edit."
      assert source(single(:monster, [])) =~ "single-module output"
    end
  end

  describe "trimmed code still works" do
    test "the smallest multi-module configuration round-trips" do
      flags = [json: false, verify: false, accessors: false, moduledoc: false]
      root = unique("GenFlagsRun")
      opts = [namespace: root, wire_module: Module.concat([root, "Wire"])] ++ flags

      schemas(:monster)
      |> Codegen.generate_all(opts)
      |> Flatbuf.Test.CodegenCompiler.compile_artifacts!()

      monster = Module.concat([root, "Monster"])

      value = %{
        name: "m",
        hp: 7,
        weapons: [%{name: "w"}],
        equipped: {:Motto, "x"},
        name_hash: "m"
      }

      assert {:ok, bin} = monster.encode(value)
      assert {:ok, decoded} = monster.decode(bin)
      assert decoded.name == "m"
      assert decoded.equipped == {:Motto, "x"}
      assert [%{name: "w", damage: 3}] = decoded.weapons

      exports = monster.__info__(:functions)
      refute {:verify, 1} in exports
      refute {:to_json, 1} in exports
      refute {:decode_field_hp, 2} in exports
      assert {:decode_at, 2} in exports
    end

    test "the smallest single-module configuration round-trips" do
      module = Module.concat([unique("GenFlagsRun"), "Fb"])
      flags = [json: false, verify: false, moduledoc: false, roots: ["Monster"]]

      schemas(:monster)
      |> Codegen.generate_all([single_module: module] ++ flags)
      |> Flatbuf.Test.CodegenCompiler.compile_artifacts!()

      value = %{
        name: "m",
        hp: 7,
        weapons: [%{name: "w"}],
        equipped: {:Motto, "x"},
        name_hash: "m"
      }

      assert {:ok, bin} = module.encode_monster(value)
      assert {:ok, decoded} = module.decode_monster(bin)
      assert decoded.equipped == {:Motto, "x"}
      assert [%{name: "w", damage: 3}] = decoded.weapons

      exports = module.__info__(:functions)
      refute {:verify_monster, 1} in exports
      refute {:to_json_monster, 1} in exports
      refute {:decode_weapon, 1} in exports
    end
  end
end
