defmodule Flatbuf.ArrowCodecTest do
  @moduledoc """
  The module the `arrow` consumer project generates — one module for
  the Apache Arrow IPC schemas (`test/fixtures/arrow/`), rooted at
  `Message` and `Footer`, without JSON, verifier, or docs:

      mix flatbuf.gen Message.fbs File.fbs Schema.fbs Tensor.fbs SparseTensor.fbs \\
        --single-module Arrow.Ipc.Flatbuf --root Message --root Footer \\
        --no-json --no-verify --no-moduledoc

  It is committed to that project and built with
  `--warnings-as-errors` and dialyzer there, so the generated source
  has to be clean under both: no clause or helper for a scalar kind or
  feature the schemas never use.
  """

  use ExUnit.Case, async: true

  import Flatbuf.Test.SingleModule, only: [compile_warnings: 1]

  alias Flatbuf.Codegen
  alias Flatbuf.Schema.Resolver
  alias Flatbuf.Test.CodegenCompiler
  alias Flatbuf.Test.Dialyzer

  @arrow_dir Path.expand("../fixtures/arrow", __DIR__)
  @embedded [roots: ["Message", "Footer"], json: false, verify: false, moduledoc: false]
  @exclude [exclude: ["Tensor", "SparseTensor"]]

  defp schemas do
    for file <- ~w(Message File Schema Tensor SparseTensor) do
      {:ok, schema} = Resolver.resolve_path(Path.join(@arrow_dir, file <> ".fbs"))
      schema
    end
  end

  defp generate(module, opts),
    do: Codegen.generate_all(schemas(), [single_module: module] ++ opts)

  defp unique(prefix),
    do: Module.concat([prefix <> "#{System.unique_integer([:positive])}", "Fb"])

  # Compiled into the VM once per configuration, under fixed names.
  defp codec(:full), do: load(ArrowCodecTest.Full, @embedded)
  defp codec(:trimmed), do: load(ArrowCodecTest.Trimmed, @embedded ++ @exclude)
  defp codec(:trimmed_all), do: load(ArrowCodecTest.TrimmedAll, @exclude)

  defp load(module, opts) do
    [^module] = module |> generate(opts) |> CodegenCompiler.compile_artifacts!()
    # Built at runtime so the type checker does not check the calls
    # below against one particular generated module.
    Module.concat([module])
  end

  defp record_batch do
    %{
      version: :V5,
      bodyLength: 4096,
      header:
        {:RecordBatch,
         %{
           length: 1000,
           nodes: for(i <- 1..10, do: %{length: 1000, null_count: i}),
           buffers: for(i <- 1..20, do: %{offset: i * 64, length: 64}),
           compression: %{codec: :ZSTD, method: :BUFFER},
           variadicBufferCounts: [1, 2]
         }},
      custom_metadata: []
    }
  end

  defp schema_message do
    types = [
      {:Int, %{bitWidth: 32, is_signed: true}},
      {:Utf8, %{}},
      {:FloatingPoint, %{precision: :DOUBLE}},
      {:Timestamp, %{unit: :MICROSECOND, timezone: "UTC"}},
      {:Bool, %{}}
    ]

    fields =
      for i <- 1..20 do
        %{
          name: "column_#{i}",
          nullable: rem(i, 2) == 0,
          type: Enum.at(types, rem(i, 5)),
          dictionary: nil,
          children: [],
          custom_metadata: if(rem(i, 7) == 0, do: [%{key: "k", value: "v"}], else: [])
        }
      end

    %{
      version: :V5,
      bodyLength: 0,
      header:
        {:Schema,
         %{
           endianness: :Little,
           fields: fields,
           custom_metadata: [%{key: "pandas", value: "{}"}],
           features: [:COMPRESSED_BODY]
         }},
      custom_metadata: []
    }
  end

  defp tensor_message do
    %{
      version: :V5,
      bodyLength: 8,
      header:
        {:Tensor,
         %{
           type: {:Int, %{bitWidth: 8, is_signed: false}},
           shape: [%{size: 2, name: "x"}],
           strides: [1],
           data: %{offset: 0, length: 8}
         }},
      custom_metadata: []
    }
  end

  describe "the embedded configuration" do
    test "compiles without warnings" do
      assert compile_warnings(generate(unique("ArrowCodecWarn"), @embedded)) == []
    end

    @tag :dialyzer
    @tag timeout: 600_000
    test "is dialyzer-clean" do
      assert Dialyzer.warnings(generate(unique("ArrowCodecDialyzer"), @embedded)) == []
    end

    test "contains no helper for a scalar kind the schemas do not use" do
      [{_module, source}] = generate(unique("ArrowCodecKinds"), @embedded)

      # Arrow's schemas use bool, byte/ubyte (enums and union
      # discriminators), short, int and long — no 16/32/64-bit unsigned
      # fields and no floats.
      for kind <- ~w(u16 u32 u64 f32 f64) do
        refute source =~ "wire_check_#{kind}(", "unexpected #{kind} helper"
        refute source =~ "wire_put_#{kind}(", "unexpected #{kind} helper"
        refute source =~ "wire_pack_#{kind}(", "unexpected #{kind} helper"
      end

      refute source =~ "atomics"
      refute source =~ "fnv"
      refute source =~ "verify"
      refute source =~ "json"
    end

    test "round-trips a record batch and a schema message" do
      codec = codec(:full)

      for message <- [record_batch(), schema_message(), tensor_message()] do
        assert {:ok, bin} = codec.encode_message(message)
        assert {:ok, decoded} = codec.decode_message(bin)
        assert {:ok, ^decoded} = codec.decode_message(bin, budget: byte_size(bin))
        # Everything given comes back; fields left out come back as
        # their defaults.
        assert Map.take(decoded, Map.keys(message)) |> Map.delete(:header) ==
                 Map.delete(message, :header)

        {variant, value} = message.header
        assert {^variant, decoded_value} = decoded.header
        assert Map.take(decoded_value, Map.keys(value)) == value
      end
    end
  end

  describe "with Tensor and SparseTensor excluded" do
    test "compiles without warnings" do
      assert compile_warnings(generate(unique("ArrowCodecWarn"), @embedded ++ @exclude)) == []
    end

    @tag :dialyzer
    @tag timeout: 600_000
    test "is dialyzer-clean" do
      artifacts = generate(unique("ArrowCodecDialyzer"), @embedded ++ @exclude)
      assert Dialyzer.warnings(artifacts) == []
    end

    test "the tables and everything only they reach are gone" do
      [{_module, full}] = generate(ArrowCodecTest.Src, @embedded)
      [{_module, trimmed}] = generate(ArrowCodecTest.Src, @embedded ++ @exclude)

      assert full =~ "@tag_tensor "
      assert full =~ "sparse_matrix_compressed_axis_value"

      # Tables, the union and enum only SparseTensor used, their types.
      for gone <-
            ~w(@tag_tensor @tag_sparse_tensor tensor_dim sparse_tensor_index sparse_matrix
               tensor_t( indptrType) do
        refute trimmed =~ gone, "#{gone} is still in the output"
      end

      # The union members remain as names, in the errors.
      assert trimmed =~ "{:excluded_union_member, :Tensor}"
      assert trimmed =~ "{:excluded_union_member, :SparseTensor}"
      refute trimmed =~ "| {:Tensor,"

      assert byte_size(trimmed) < byte_size(full)
    end

    test "an excluded union member is a clear decode error" do
      {:ok, bin} = codec(:full).encode_message(tensor_message())

      assert codec(:trimmed).decode_message(bin) ==
               {:error, {:excluded_union_member, :Tensor}}

      assert codec(:trimmed).decode_size_prefixed_message(
               <<byte_size(bin)::little-32, bin::binary>>
             ) ==
               {:error, {:excluded_union_member, :Tensor}}
    end

    test "an excluded union member is a clear encode error" do
      codec = codec(:trimmed)

      assert codec.encode_message(tensor_message()) ==
               {:error, {:excluded_union_member, :Tensor}}

      assert codec.encode_size_prefixed_message(%{header: {:SparseTensor, %{}}}) ==
               {:error, {:excluded_union_member, :SparseTensor}}
    end

    test "the other members are unaffected and byte-identical" do
      for message <- [record_batch(), schema_message()] do
        assert {:ok, bin} = codec(:full).encode_message(message)
        assert {:ok, ^bin} = codec(:trimmed).encode_message(message)
        assert codec(:trimmed).decode_message(bin) == codec(:full).decode_message(bin)
      end
    end

    test "verify and JSON report the excluded member too" do
      codec = codec(:trimmed_all)
      {:ok, bin} = codec(:full).encode_message(tensor_message())

      assert codec.verify_message(bin) ==
               {:error, {:excluded_union_member, :Tensor}, [:header, :Tensor]}

      assert_raise ArgumentError, ~r/union member Tensor is excluded/, fn ->
        codec.to_json_message(tensor_message())
      end

      assert_raise ArgumentError, ~r/union member Tensor is excluded/, fn ->
        codec.from_json_message(~s({"header_type": "Tensor", "header": {}}))
      end

      # Without `:roots`, every remaining table is still an entry point.
      assert function_exported?(codec, :decode_record_batch, 1)
      refute function_exported?(codec, :decode_tensor, 1)
      refute function_exported?(codec, :decode_sparse_tensor, 1)
      # SparseTensor's index tables are reachable from nothing else, but
      # are tables in their own right, hence roots — and keep the enum
      # one of them uses.
      assert function_exported?(codec, :decode_sparse_tensor_index_coo, 1)
      assert function_exported?(codec, :sparse_matrix_compressed_axis_value, 1)
    end
  end

  describe "exclude validation" do
    test "an unknown table is an error naming it" do
      assert {:error, {:unknown_exclude, "Nope"} = reason} =
               Codegen.validate(schemas(), single_module: X.Y, exclude: ["Nope"])

      assert Codegen.format_error(reason) =~ ~s(exclude "Nope" does not name a table)
    end

    test "a table cannot be both a root and excluded" do
      assert {:error, {:invalid_option, message}} =
               Codegen.validate(schemas(),
                 single_module: X.Y,
                 roots: ["Message"],
                 exclude: ["Arrow.Ipc.Flatbuf.Message"]
               )

      assert message =~ "both a root and excluded"
    end

    test "a table a kept field refers to directly cannot be excluded" do
      assert {:error, {:invalid_option, message}} =
               Codegen.validate(schemas(), single_module: X.Y, exclude: ["Schema"])

      assert message =~ "cannot exclude Arrow.Ipc.Flatbuf.Schema"
      assert message =~ "field schema of Arrow.Ipc.Flatbuf.Footer"
    end

    test "excluding needs single-module output" do
      assert {:error, {:invalid_option, message}} =
               Codegen.validate(schemas(), wire_module: X.Wire, exclude: ["Tensor"])

      assert message =~ "exclude only applies to single-module output"
    end

    test "an excluded table's own references do not keep it alive" do
      # KeyValue is reached from Schema/Field/Message/Footer: excluding
      # Tensor must not take shared types with it.
      [{_module, source}] = generate(ArrowCodecTest.Src, @embedded ++ @exclude)
      assert source =~ "@tag_key_value "
      assert source =~ "@type buffer_t ::"
    end
  end
end
