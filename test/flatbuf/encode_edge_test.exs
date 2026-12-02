defmodule Flatbuf.EncodeEdgeTest do
  @moduledoc """
  Encoder corners that were wrong and are pinned here, in both output
  shapes:

    * `(force_align: N)` on a vector of structs whose size is not a
      multiple of `N` — elements were each padded to `N`, which broke
      the vector apart (elements must be contiguous);
    * `:nan` / `:infinity` / `:neg_infinity` in a struct's float field
      — decoded fine, could not be encoded again;
    * a wrong-typed value for a `(hash: ...)` field — raised instead of
      returning an encode error;
    * a vector of `(key)`ed tables with an element that leaves the key
      out (or an enum key) — sorted by something other than the value
      written, so the vector was not in key order on the wire.
  """

  use ExUnit.Case, async: true

  alias Flatbuf.Test.CodegenCompiler
  alias Flatbuf.Test.Flatc

  @schema """
  namespace EncodeEdge;

  struct V3 { x: float; y: float; z: float; }
  struct Wide { d: double; ds: [double : 2]; f: float; fs: [float : 3]; }

  enum Rank : short { Low = 10, Mid = 5, High = 1 }

  table Entry { id: uint = 7 (key); note: string; }
  table Ranked { rank: Rank = Mid (key); note: string; }

  table Doc {
    entries: [Entry];
    ranked: [Ranked];
    vs: [V3] (force_align: 16);
    natural: [V3];
    v: V3;
    wide: Wide;
    wides: [Wide];
    h: uint (hash: "fnv1a_32");
    opt_h: ulong = null (hash: "fnv1_64");
  }

  root_type Doc;
  """

  CodegenCompiler.compile_source!(@schema, wire_module: EncodeEdge.Wire)
  CodegenCompiler.compile_source!(@schema, single_module: EncodeEdge.One)

  import Flatbuf.Test.SingleModule, only: [plain: 1]

  # Encode with both outputs (which must agree byte for byte), decode
  # with both, return the buffer and the decoded map.
  defp roundtrip(value) do
    assert {:ok, bin} = EncodeEdge.Doc.encode(value)
    assert {:ok, ^bin} = EncodeEdge.One.encode_doc(value)
    assert {:ok, struct} = EncodeEdge.Doc.decode(bin)
    assert {:ok, map} = EncodeEdge.One.decode_doc(bin)
    assert plain(struct) == map
    assert :ok = EncodeEdge.Doc.verify(bin)
    {bin, map}
  end

  defp v3s(n), do: for(i <- 1..n, do: %{x: i * 1.0, y: i + 0.5, z: -i * 1.0})

  describe "force_align on a vector of structs" do
    test "elements stay contiguous" do
      for n <- 1..5 do
        {_bin, decoded} = roundtrip(%{vs: v3s(n)})
        assert decoded.vs == v3s(n)
      end
    end

    test "the vector body starts at the forced alignment" do
      {bin, _decoded} = roundtrip(%{vs: v3s(3), natural: v3s(2)})

      root = EncodeEdge.Wire.root_table_pos(bin)

      # `vs` is the third field: vtable slot 8.
      vec =
        EncodeEdge.Wire.follow_uoffset(
          bin,
          root + EncodeEdge.Wire.read_vtable_field(bin, root, 8)
        )

      assert rem(vec + 4, 16) == 0
      assert EncodeEdge.Wire.read_vector_count(bin, vec) == 3
    end

    test "flatc reads the same elements" do
      if Flatc.available?() do
        path =
          Path.join(System.tmp_dir!(), "encode_edge_#{System.unique_integer([:positive])}.fbs")

        File.write!(path, @schema)

        try do
          {bin, _decoded} = roundtrip(%{vs: v3s(3)})
          assert {:ok, json} = Flatc.binary_to_json(path, bin, defaults_json: false)

          assert json["vs"] == [
                   %{"x" => 1.0, "y" => 1.5, "z" => -1.0},
                   %{"x" => 2.0, "y" => 2.5, "z" => -2.0},
                   %{"x" => 3.0, "y" => 3.5, "z" => -3.0}
                 ]
        after
          File.rm(path)
        end
      end
    end
  end

  describe "IEEE specials in struct float fields" do
    test "round-trip in a struct field, a fixed array, and a vector of structs" do
      v = %{x: :nan, y: :infinity, z: :neg_infinity}

      wide = %{
        d: :neg_infinity,
        ds: [:nan, 1.5],
        f: :infinity,
        fs: [0.5, :nan, :neg_infinity]
      }

      {_bin, decoded} = roundtrip(%{v: v, wide: wide, wides: [wide, wide], natural: [v]})
      assert decoded.v == v
      assert decoded.wide == wide
      assert decoded.wides == [wide, wide]
      assert decoded.natural == [v]
    end

    test "a decoded struct holding a special encodes again" do
      {_bin, decoded} = roundtrip(%{v: %{x: 1.0, y: :nan, z: 2.0}})
      assert {again, ^decoded} = roundtrip(decoded)
      assert {:ok, ^again} = EncodeEdge.Doc.encode(decoded)
    end

    test "a non-number is still rejected with a tagged error" do
      for encode <- [&EncodeEdge.Doc.encode/1, &EncodeEdge.One.encode_doc/1] do
        assert encode.(%{v: %{x: "1.0", y: 0.0, z: 0.0}}) ==
                 {:error, {:invalid_scalar, :x, :f32, "1.0"}}

        assert encode.(%{wide: %{d: 0.0, ds: [:oops, 0.0], f: 0.0, fs: []}}) ==
                 {:error, {:invalid_scalar, :ds, :f64, :oops}}
      end
    end
  end

  describe "vectors of keyed tables" do
    test "an element without the key sorts as the key's default" do
      entries = [%{id: 9, note: "nine"}, %{note: "default"}, %{id: 3, note: "three"}, %{id: 8}]
      {bin, decoded} = roundtrip(%{entries: entries})

      assert Enum.map(decoded.entries, & &1.id) == [3, 7, 8, 9]
      assert Enum.map(decoded.entries, & &1.note) == ["three", "default", nil, "nine"]

      # ... which is what the binary search of the multi-module
      # accessors (and of every other FlatBuffers reader) relies on.
      root = EncodeEdge.Wire.root_table_pos(bin)
      assert EncodeEdge.Doc.find_entries_by_id(bin, root, 7).note == "default"
      assert EncodeEdge.Doc.find_entries_by_id(bin, root, 9).note == "nine"
    end

    test "an enum key sorts by its value, not its name" do
      ranked = [%{rank: :Low, note: "10"}, %{note: "5"}, %{rank: :High, note: "1"}]
      {_bin, decoded} = roundtrip(%{ranked: ranked})
      assert Enum.map(decoded.ranked, & &1.rank) == [:High, :Mid, :Low]
    end

    test "the keyed lookup searches an enum key by value as well" do
      ranked = [%{rank: :Low, note: "10"}, %{note: "5"}, %{rank: :High, note: "1"}]
      {bin, _decoded} = roundtrip(%{ranked: ranked})
      root = EncodeEdge.Wire.root_table_pos(bin)

      for {rank, note} <- [Low: "10", Mid: "5", High: "1"] do
        assert %{rank: ^rank, note: ^note} = EncodeEdge.Doc.find_ranked_by_rank(bin, root, rank)
      end

      {bin, _decoded} = roundtrip(%{ranked: [%{rank: :Low}, %{rank: :High}]})
      root = EncodeEdge.Wire.root_table_pos(bin)
      assert EncodeEdge.Doc.find_ranked_by_rank(bin, root, :Mid) == nil
    end
  end

  describe "a wrong-typed value for a hash field" do
    test "is an encode error, not a raise" do
      for encode <- [&EncodeEdge.Doc.encode/1, &EncodeEdge.One.encode_doc/1] do
        assert encode.(%{h: 1.5}) == {:error, {:invalid_scalar, :h, :u32, 1.5}}
        assert encode.(%{h: :atom}) == {:error, {:invalid_scalar, :h, :u32, :atom}}
        assert encode.(%{opt_h: [1]}) == {:error, {:invalid_scalar, :opt_h, :u64, [1]}}

        assert encode.(%{h: 0x1_0000_0000}) ==
                 {:error, {:scalar_out_of_range, :h, :u32, 0x1_0000_0000}}
      end
    end

    test "strings are hashed and integers pass through, as before" do
      {_bin, decoded} = roundtrip(%{h: "foo", opt_h: "foo"})
      assert decoded.h == 0xA9F37ED7
      assert decoded.opt_h == 0xD8CBC7186BA13533

      {_bin, decoded} = roundtrip(%{h: 7, opt_h: nil})
      assert decoded.h == 7
      assert decoded.opt_h == nil
    end
  end
end
