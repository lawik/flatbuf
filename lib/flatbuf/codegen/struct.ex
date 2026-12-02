defmodule Flatbuf.Codegen.Struct do
  @moduledoc """
  Emits an Elixir module for a FlatBuffers `struct` declaration.

  Structs have fixed inline layout — the generated module knows every
  field's offset, size, and alignment at compile time. The reader uses
  position arithmetic, the writer constructs a single binary.
  """

  alias Flatbuf.Codegen.Naming
  alias Flatbuf.Schema
  alias Flatbuf.Schema.Enum, as: SchemaEnum
  alias Flatbuf.Schema.Struct, as: SchemaStruct

  @spec generate(SchemaStruct.t(), Schema.t(), keyword()) :: {module(), String.t()}
  def generate(%SchemaStruct{} = s, %Schema{} = schema, opts) do
    wire_module = Keyword.fetch!(opts, :wire_module)
    # The `:namespace` override is threaded explicitly (trailing `ns`
    # arg) through every helper that maps FQNs to module names.
    ns = Keyword.get(opts, :namespace)
    module_name = fqn_to_module(s.name, ns)
    module_atom = Module.concat([module_name])

    compact? = Keyword.get(opts, :compact, false)

    defstruct_fields = build_defstruct(s)
    type_spec = build_type_spec(s, schema, ns)
    encode_body = build_encode(s, schema, ns, compact?)
    array_helpers = build_array_helpers(s, schema, ns, compact?)
    json_funs = if Keyword.get(opts, :json, true), do: build_json_funs(s, schema, ns), else: ""

    decode_funs =
      if compact?,
        do: build_compact_decode(s, schema, ns),
        else: build_decode_at(s, schema, ns)

    source = """
    defmodule #{module_name} do
      #{Flatbuf.Codegen.moduledoc(opts, "Generated from FlatBuffers struct #{s.name}. Do not edit.")}

      alias #{inspect(wire_module)}, as: Wire

      defstruct #{defstruct_fields}
      @type t :: #{type_spec}

      @doc false
      def __flatbuf__(:struct_size), do: #{s.size}
      def __flatbuf__(:struct_align), do: #{s.align}

    #{decode_funs}
      @doc "Serialize this struct to a binary of exactly `#{s.size}` bytes."
      @spec encode(t() | map()) :: binary()
      def encode(value) do
        _ = value
    #{encode_body}  end
    #{if compact?, do: compact_encode_vec(), else: float_helpers(s, schema)}#{json_funs}
    #{array_helpers}end
    """

    {module_atom, source}
  end

  defp build_decode_at(s, schema, ns) do
    """
      @doc "Decode a struct from `buf` at the given absolute position."
      @spec decode_at(binary(), non_neg_integer()) :: t()
      def decode_at(buf, pos) do
        %__MODULE__{
    #{build_decode(s, schema, ns)}    }
      end
    """
  end

  # ----------------------------------------------------------------------
  # Compact flavor (single-module output)
  #
  # A struct's layout is fixed, so the whole struct — nested structs
  # included — is read with ONE binary pattern instead of a read per
  # field, and a vector (or fixed array) of structs is a walk over a
  # sub-binary with that same pattern.
  # ----------------------------------------------------------------------

  defp build_compact_decode(s, schema, ns) do
    {full, expr, _n} = compact_pattern(s, schema, ns, 0, false)
    {trimmed, ^expr, _n} = compact_pattern(s, schema, ns, 0, true)
    full = Enum.join(full, ", ")
    trimmed = Enum.join(trimmed, ", ")

    # Only a struct that ends in padding has a shorter "last element"
    # form; for the others that clause would repeat the general one.
    last_clause =
      if trimmed == full do
        ""
      else
        "  def decode_vec(<<#{trimmed}>>), do: [#{expr}]\n\n"
      end

    """
      @doc "Decode a struct from `buf` at the given absolute position."
      @spec decode_at(binary(), non_neg_integer()) :: t()
      def decode_at(buf, pos) do
        <<_::binary-size(^pos), #{trimmed}, _::binary>> = buf
        #{expr}
      end

      @doc false
      # Decode a binary holding back-to-back structs (a vector body or
      # a fixed array). Padding after the last field of the LAST struct
      # may be missing — see `read_size/2`.
      def decode_vec(<<>>), do: []

    #{last_clause}  def decode_vec(<<#{full}, rest::binary>>) do
        [#{expr} | decode_vec(rest)]
      end
    """
  end

  @doc false
  # The number of bytes a read of `type` touches: everything up to the
  # end of its last scalar, i.e. its size minus any padding after the
  # last field (of the last nested struct or array element). The
  # field-at-a-time readers of the regular output never look at that
  # padding, so a struct sitting at the very end of a buffer decodes
  # even when the padding was cut off; the pattern-based readers
  # require exactly the same bytes, no more.
  @spec read_size(Flatbuf.Schema.type_spec(), Schema.t()) :: non_neg_integer()
  def read_size({:struct, fqn}, schema) do
    %SchemaStruct{layout: layout} = Schema.get(schema, fqn)
    last = List.last(layout)
    last.offset + read_size(last.field.type, schema)
  end

  def read_size({:array, inner, count}, schema) do
    {elem_size, _align} = scalar_or_struct_size_align(inner, schema)
    (count - 1) * elem_size + read_size(inner, schema)
  end

  def read_size(scalar_or_enum, schema),
    do: scalar_or_enum |> scalar_or_struct_size_align(schema) |> elem(0)

  defp compact_encode_vec() do
    """

      @doc false
      # A list of structs serialized back to back, as iodata.
      def encode_vec([item | rest]), do: [encode(item) | encode_vec(rest)]
      def encode_vec([]), do: []
    """
  end

  # `{segments, expr, next_var}`: the bit-syntax segments covering the
  # struct's bytes (interior padding included) and the expression
  # building its value from the variables those segments bind (`v0`,
  # `v1`, … numbered from `n`). With `trim?` the segments stop at the
  # end of the last scalar (`read_size/2`); without, they cover the
  # struct's full size.
  defp compact_pattern(%SchemaStruct{} = s, schema, ns, n, trim?) do
    last = length(s.layout) - 1

    {segments, fields, cursor, n} =
      s.layout
      |> Enum.with_index()
      |> Enum.reduce({[], [], 0, n}, fn {entry, index}, {segments, fields, cursor, n} ->
        f = entry.field
        segments = pad_segment(segments, entry.offset - cursor)

        {field_segments, expr, n} =
          compact_field(f.type, entry, schema, ns, n, trim? and index == last)

        {Enum.reverse(field_segments) ++ segments, ["#{f.name}: #{expr}" | fields],
         entry.offset + entry.size, n}
      end)

    segments = if trim?, do: segments, else: pad_segment(segments, s.size - cursor)
    expr = "%#{fqn_to_module(s.name, ns)}{" <> Enum.join(Enum.reverse(fields), ", ") <> "}"
    {Enum.reverse(segments), expr, n}
  end

  defp pad_segment(segments, 0), do: segments
  defp pad_segment(segments, pad) when pad > 0, do: ["_::size(#{pad * 8})" | segments]

  defp compact_field({:scalar, :bool}, _entry, _schema, _ns, n, _trim?),
    do: {["v#{n}::8"], "v#{n} != 0", n + 1}

  defp compact_field({:scalar, kind}, _entry, _schema, _ns, n, _trim?) when kind in [:f32, :f64],
    do:
      {["v#{n}::little-#{Schema.scalar_size(kind) * 8}"], "Wire.#{kind}_from_bits(v#{n})", n + 1}

  defp compact_field({:scalar, kind}, _entry, _schema, _ns, n, _trim?),
    do: {["v#{n}::#{scalar_bin_spec(kind)}"], "v#{n}", n + 1}

  defp compact_field({:enum, fqn}, _entry, schema, ns, n, trim?) do
    %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
    {[segment], value, n} = compact_field({:scalar, u}, nil, schema, ns, n, trim?)
    {[segment], "#{fqn_to_module(fqn, ns)}.from_value(#{value})", n}
  end

  defp compact_field({:struct, fqn}, _entry, schema, ns, n, trim?),
    do: compact_pattern(Schema.get(schema, fqn), schema, ns, n, trim?)

  defp compact_field({:array, inner, _count} = type, entry, schema, ns, n, trim?) do
    var = "v#{n}"
    size = if trim?, do: read_size(type, schema), else: entry.size

    expr =
      case inner do
        {:scalar, kind} ->
          "Wire.vec_#{kind}(#{var})"

        {:enum, fqn} ->
          %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
          "Enum.map(Wire.vec_#{u}(#{var}), &#{fqn_to_module(fqn, ns)}.from_value/1)"

        {:struct, fqn} ->
          "#{fqn_to_module(fqn, ns)}.decode_vec(#{var})"
      end

    {["#{var}::binary-size(#{size})"], expr, n + 1}
  end

  # `:nan` / `:infinity` / `:neg_infinity` are how the decoder reports
  # the IEEE 754 specials, and a `float` bit-syntax segment accepts
  # none of them — so a struct holding one could be decoded but not
  # encoded again. Float fields go through a per-width helper that
  # writes the specials as their bit patterns. (The compact flavor
  # uses the Wire module's `f32_bin/1` / `f64_bin/1` instead.)
  defp float_helpers(s, schema) do
    kinds = s |> float_kinds(schema) |> Enum.uniq() |> Enum.sort()

    Enum.map_join(kinds, "", fn kind ->
      {bits, nan, inf, neg_inf} =
        case kind do
          :f32 -> {32, "0x7FC00000", "0x7F800000", "0xFF800000"}
          :f64 -> {64, "0x7FF8000000000000", "0x7FF0000000000000", "0xFFF0000000000000"}
        end

      """

        defp __#{kind}__(:nan), do: <<#{nan}::little-#{bits}>>
        defp __#{kind}__(:infinity), do: <<#{inf}::little-#{bits}>>
        defp __#{kind}__(:neg_infinity), do: <<#{neg_inf}::little-#{bits}>>
        defp __#{kind}__(value), do: <<value::little-float-#{bits}>>
      """
    end)
  end

  # Float kinds this struct's own encoder writes (direct fields and
  # fixed arrays; nested structs encode themselves).
  defp float_kinds(%SchemaStruct{fields: fields}, _schema) do
    Enum.flat_map(fields, fn f ->
      case f.type do
        {:scalar, kind} when kind in [:f32, :f64] -> [kind]
        {:array, {:scalar, kind}, _n} when kind in [:f32, :f64] -> [kind]
        _ -> []
      end
    end)
  end

  defp build_json_funs(s, schema, ns) do
    to_json_body = build_to_json_map(s, schema, ns)
    from_json_body = build_from_json_map(s, schema, ns)

    """

      @doc false
      def __to_json_map__(value) when is_map(value) do
        %{
    #{to_json_body}    }
      end

      @doc false
      def __from_json_map__(map) when is_map(map) do
        %__MODULE__{
    #{from_json_body}    }
      end
    """
  end

  defp build_defstruct(s) do
    parts =
      Enum.map(s.fields, fn f ->
        "#{f.name}: #{inspect(default_for(f.type))}"
      end)

    "[" <> Enum.join(parts, ", ") <> "]"
  end

  defp default_for({:scalar, kind}), do: Schema.scalar_default(kind)
  defp default_for({:enum, _}), do: nil
  defp default_for({:struct, _}), do: nil
  defp default_for({:array, _, _}), do: []
  defp default_for(_), do: nil

  defp build_type_spec(s, schema, ns) do
    parts =
      Enum.map(s.fields, fn f ->
        "#{f.name}: #{type_for(f.type, schema, ns)}"
      end)

    "%__MODULE__{" <> Enum.join(parts, ", ") <> "}"
  end

  defp type_for({:scalar, :bool}, _, _ns), do: "boolean()"
  defp type_for({:scalar, k}, _, _ns) when k in [:f32, :f64], do: "float()"
  defp type_for({:scalar, _}, _, _ns), do: "integer()"

  defp type_for({:enum, fqn}, _, ns) do
    fqn_to_module(fqn, ns) <> ".t()"
  end

  defp type_for({:struct, fqn}, _, ns) do
    fqn_to_module(fqn, ns) <> ".t()"
  end

  defp type_for({:array, inner, _n}, schema, ns) do
    "[#{type_for(inner, schema, ns)}]"
  end

  defp type_for(_, _, _ns), do: "any()"

  defp build_decode(s, schema, ns) do
    s.layout
    |> Enum.map_join("", fn entry ->
      f = entry.field
      read_expr = decode_at_expr(f.type, "pos + #{entry.offset}", schema, ns)
      "      #{f.name}: #{read_expr},\n"
    end)
    |> trim_trailing_comma()
  end

  defp decode_at_expr({:scalar, kind}, pos_expr, _schema, _ns),
    do: "Wire.read_#{kind}(buf, #{pos_expr})"

  defp decode_at_expr({:enum, fqn}, pos_expr, schema, ns) do
    %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
    "#{fqn_to_module(fqn, ns)}.from_value(Wire.read_#{u}(buf, #{pos_expr}))"
  end

  defp decode_at_expr({:struct, fqn}, pos_expr, _schema, ns),
    do: "#{fqn_to_module(fqn, ns)}.decode_at(buf, #{pos_expr})"

  defp decode_at_expr({:array, inner, n}, pos_expr, schema, ns) do
    {elem_size, _} = scalar_or_struct_size_align(inner, schema)
    inner_decoder = decode_at_expr(inner, "(#{pos_expr}) + i * #{elem_size}", schema, ns)
    "(for i <- 0..#{n - 1}, do: #{inner_decoder})"
  end

  defp scalar_or_struct_size_align({:scalar, kind}, _),
    do: {Schema.scalar_size(kind), Schema.scalar_size(kind)}

  defp scalar_or_struct_size_align({:enum, fqn}, schema) do
    %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
    sz = Schema.scalar_size(u)
    {sz, sz}
  end

  defp scalar_or_struct_size_align({:struct, fqn}, schema) do
    %SchemaStruct{size: size, align: align} = Schema.get(schema, fqn)
    {size, align}
  end

  defp scalar_or_struct_size_align({:array, inner, n}, schema) do
    {sz, al} = scalar_or_struct_size_align(inner, schema)
    {sz * n, al}
  end

  defp build_encode(s, schema, ns, compact?) do
    # Build the binary in source-declared order using pure binary syntax.
    # Padding is emitted as a `0::size(N)` bit-spec — not a nested
    # binary literal, which Elixir parses as a `>>` operator soup.
    binary_parts =
      Enum.map(s.layout, fn entry ->
        f = entry.field
        pad = entry.offset - inferred_pos(s.layout, entry)
        pad_part = if pad > 0, do: "0::size(#{pad * 8})", else: ""
        value_part = encode_field_part(f, schema, ns, compact?)

        case pad_part do
          "" -> value_part
          _ -> "#{pad_part}, #{value_part}"
        end
      end)

    tail_pad = s.size - tail_offset_after_last(s.layout)
    tail = if tail_pad > 0, do: ", 0::size(#{tail_pad * 8})", else: ""

    "    <<" <>
      Enum.join(binary_parts, ", ") <> tail <> ">>" <> "\n  "
  end

  defp inferred_pos([], _entry), do: 0

  defp inferred_pos(layout, entry) do
    case Enum.find_index(layout, &(&1 == entry)) do
      0 ->
        0

      i ->
        prev = Enum.at(layout, i - 1)
        prev.offset + prev.size
    end
  end

  defp tail_offset_after_last([]), do: 0

  defp tail_offset_after_last(layout) do
    last = List.last(layout)
    last.offset + last.size
  end

  # Every scalar headed for the wire goes through `Wire.check_scalar!/3`
  # first — Elixir binary construction truncates out-of-range integers
  # silently, and a struct encoder built from `<<v::little-16>>` parts
  # would otherwise corrupt data without a word. The throw is caught by
  # the enclosing table's generated `encode/1`.
  defp encode_field_part(f, schema, ns, compact?) do
    val = "Map.get(value, #{inspect(f.name)}, #{inspect(default_for(f.type))})"

    case f.type do
      {:scalar, :bool} ->
        "(if #{checked(val, :bool, f.name, compact?)}, do: 1, else: 0)::8"

      {:scalar, kind} ->
        scalar_part(checked(val, kind, f.name, compact?), kind, compact?)

      {:enum, fqn} ->
        %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
        spec = scalar_bin_spec(u)
        value = "#{fqn_to_module(fqn, ns)}.value(#{val})"
        "(#{checked(value, check_kind(u), f.name, compact?)})::#{spec}"

      {:struct, fqn} ->
        "(#{fqn_to_module(fqn, ns)}.encode(#{val}))::binary"

      {:array, _inner, _n} ->
        # Encoded by a per-field helper; here we just splice its result.
        "(__encode_arr_#{f.name}(value))::binary"
    end
  end

  defp checked(val_expr, kind, field_name, false),
    do: "Wire.check_scalar!(#{val_expr}, #{inspect(kind)}, #{inspect(field_name)})"

  defp checked(val_expr, kind, field_name, true),
    do: "Wire.check_#{kind}(#{val_expr}, #{inspect(field_name)})"

  # One validated scalar as a bit-syntax segment. `:nan` / `:infinity`
  # / `:neg_infinity` — this library's spelling of the IEEE 754
  # specials, and what a decode returns for them — are not floats, so
  # a float goes through the Wire helper that writes their bit
  # patterns instead of a `float` segment.
  defp scalar_part(checked, kind, compact?) when kind in [:f32, :f64] do
    if compact?,
      do: "(Wire.#{kind}_bin(#{checked}))::binary",
      else: "(__#{kind}__(#{checked}))::binary"
  end

  defp scalar_part(checked, kind, _compact?), do: "(#{checked})::#{scalar_bin_spec(kind)}"

  # Enums with a bool underlying type carry 0/1 ints out of `value/1`.
  defp check_kind(:bool), do: :u8
  defp check_kind(kind), do: kind

  # ----------------------------------------------------------------------
  # Fixed-size array helpers (one defp per array-typed struct field)
  # ----------------------------------------------------------------------

  defp build_array_helpers(s, schema, ns, compact?) do
    s.layout
    |> Enum.filter(fn entry -> match?({:array, _, _}, entry.field.type) end)
    |> Enum.map_join("\n", fn entry -> array_helper(entry.field, schema, ns, compact?) end)
  end

  defp array_helper(f, schema, ns, compact?) do
    {:array, inner, n} = f.type
    elem_default = inner_default(inner, schema)

    """
      defp __encode_arr_#{f.name}(value) do
        list = Map.get(value, #{inspect(f.name)}, [])
        list = list ++ List.duplicate(#{inspect(elem_default)}, max(0, #{n} - length(list)))
        list = Enum.take(list, #{n})
        for v <- list, into: <<>>, do: #{array_elem_bin(inner, "v", schema, f.name, ns, compact?)}
      end
    """
  end

  defp inner_default({:scalar, kind}, _), do: Schema.scalar_default(kind)
  defp inner_default({:enum, fqn}, schema), do: first_enum_atom(fqn, schema)
  defp inner_default({:struct, _}, _), do: %{}

  defp first_enum_atom(fqn, schema) do
    %SchemaEnum{variants: [{atom, _} | _]} = Schema.get(schema, fqn)
    atom
  end

  defp array_elem_bin({:scalar, :bool}, var, _, field_name, _ns, compact?),
    do: "<<(if #{checked(var, :bool, field_name, compact?)}, do: 1, else: 0)::8>>"

  defp array_elem_bin({:scalar, kind}, var, _, field_name, _ns, compact?),
    do: "<<#{scalar_part(checked(var, kind, field_name, compact?), kind, compact?)}>>"

  defp array_elem_bin({:enum, fqn}, var, schema, field_name, ns, compact?) do
    %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
    value = "#{fqn_to_module(fqn, ns)}.value(#{var})"

    "<<(#{checked(value, check_kind(u), field_name, compact?)})::#{scalar_bin_spec(u)}>>"
  end

  defp array_elem_bin({:struct, fqn}, var, _, _field_name, ns, _compact?),
    do: "#{fqn_to_module(fqn, ns)}.encode(#{var})"

  # ----------------------------------------------------------------------
  # JSON map builders
  # ----------------------------------------------------------------------

  defp build_to_json_map(s, schema, ns) do
    Enum.map_join(s.fields, "", fn f ->
      val = "Map.get(value, #{inspect(f.name)})"
      expr = json_value_expr(f.type, val, schema, ns)
      "      #{inspect(Atom.to_string(f.name))} => #{expr},\n"
    end)
  end

  defp build_from_json_map(s, schema, ns) do
    Enum.map_join(s.fields, "", fn f ->
      val = "Map.get(map, #{inspect(Atom.to_string(f.name))})"
      expr = json_from_value_expr(f.type, val, schema, ns)
      "      #{f.name}: #{expr},\n"
    end)
  end

  defp json_value_expr({:scalar, k}, val, _, _ns) when k in [:f32, :f64] do
    # NaN/Inf aren't valid JSON; emit as strings the way flatc does.
    "(case #{val} do :nan -> \"nan\"; :infinity -> \"inf\"; :neg_infinity -> \"-inf\"; v -> v end)"
  end

  defp json_value_expr({:scalar, _}, val, _, _ns), do: val

  defp json_value_expr({:enum, fqn}, val, _, ns),
    do: "#{fqn_to_module(fqn, ns)}.__to_json__(#{val})"

  defp json_value_expr({:struct, fqn}, val, _, ns),
    do: "#{fqn_to_module(fqn, ns)}.__to_json_map__(#{val})"

  defp json_value_expr({:array, inner, _n}, val, schema, ns) do
    inner_expr = json_value_expr(inner, "v", schema, ns)
    "Enum.map(#{val} || [], fn v -> #{inner_expr} end)"
  end

  defp json_from_value_expr({:scalar, k}, val, _, _ns) when k in [:f32, :f64] do
    "(case #{val} do \"nan\" -> :nan; \"inf\" -> :infinity; \"-inf\" -> :neg_infinity; v -> v end)"
  end

  defp json_from_value_expr({:scalar, _}, val, _, _ns), do: val

  defp json_from_value_expr({:enum, fqn}, val, _, ns),
    do: "#{fqn_to_module(fqn, ns)}.__from_json__(#{val})"

  defp json_from_value_expr({:struct, fqn}, val, _, ns),
    do: "#{fqn_to_module(fqn, ns)}.__from_json_map__(#{val})"

  defp json_from_value_expr({:array, inner, _n}, val, schema, ns) do
    inner_expr = json_from_value_expr(inner, "v", schema, ns)
    "Enum.map(#{val} || [], fn v -> #{inner_expr} end)"
  end

  defp scalar_bin_spec(:bool), do: "8"
  defp scalar_bin_spec(:u8), do: "8"
  defp scalar_bin_spec(:i8), do: "signed-8"
  defp scalar_bin_spec(:u16), do: "little-16"
  defp scalar_bin_spec(:i16), do: "little-signed-16"
  defp scalar_bin_spec(:u32), do: "little-32"
  defp scalar_bin_spec(:i32), do: "little-signed-32"
  defp scalar_bin_spec(:u64), do: "little-64"
  defp scalar_bin_spec(:i64), do: "little-signed-64"
  defp scalar_bin_spec(:f32), do: "little-float-32"
  defp scalar_bin_spec(:f64), do: "little-float-64"

  defp trim_trailing_comma(s) do
    String.replace(s, ~r/,\n$/, "\n")
  end

  defp fqn_to_module(fqn, ns), do: Naming.module_name(fqn, ns)
end
