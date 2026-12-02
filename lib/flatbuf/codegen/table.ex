defmodule Flatbuf.Codegen.Table do
  @moduledoc """
  Emits an Elixir module for a FlatBuffers `table` declaration.

  The emitted module includes:

  * a `defstruct` matching the table's fields,
  * `decode/2` and `decode_at/3` returning the struct, both bounded by
    the `:max_depth` / `:budget` limits,
  * `encode/1` returning a complete buffer,
  * `build/2` for nested-table assembly inside an existing builder,
  * `verify/2` (unless `verify: false`), `to_json/1` / `from_json/1`
    (unless `json: false`),
  * per-field zero-copy accessors (private under `accessors: false`).

  Internally the readers thread a `(depth, budget)` pair: `decode_at/4`
  and the `/4` field readers charge every table and vector element
  against the budget (see the Wire module's limits section), so the
  public arities are thin wrappers that set the limits up.
  """

  alias Flatbuf.Codegen.Naming
  alias Flatbuf.Schema
  alias Flatbuf.Schema.Enum, as: SchemaEnum
  alias Flatbuf.Schema.Struct, as: SchemaStruct
  alias Flatbuf.Schema.Table
  alias Flatbuf.Schema.Union, as: SchemaUnion

  @spec generate(Table.t(), Schema.t(), keyword()) :: {module(), String.t()}
  def generate(%Table{} = t, %Schema{} = schema, opts) do
    wire_module = Keyword.fetch!(opts, :wire_module)
    # The `:namespace` override is threaded explicitly (trailing `ns`
    # arg) through every helper that maps FQNs to module names.
    ns = Keyword.get(opts, :namespace)
    # Every table can serve as the root of a (possibly nested) buffer,
    # so each one gets `decode/2`, `encode/1`, and — unless switched
    # off — `verify/2`, `to_json/1`, and `from_json/1`. The schema's `root_type`
    # declaration is a hint about the canonical root; it doesn't
    # restrict which tables can act as roots.
    module_name = fqn_to_module(t.name, ns)
    module_atom = Module.concat([module_name])

    niceties = Keyword.get(opts, :niceties, [])
    json? = Keyword.get(opts, :json, true)
    verify? = Keyword.get(opts, :verify, true)
    accessors? = Keyword.get(opts, :accessors, true)
    # The compact flavor backs the single-module output (see
    # `Flatbuf.Codegen.CompactWire`): field readers are inlined into
    # `decode_at/4`, vectors are read and written whole, and scalar
    # helpers are per kind. It writes the same bytes.
    compact? = Keyword.get(opts, :compact, false)

    defstruct_fields = build_defstruct(t, schema)
    type_spec = build_type_spec(t, schema, ns)

    decode_at_fun =
      if compact?,
        do: build_compact_decode_at(t, schema, ns),
        else: build_decode_at_fun(t, schema)

    accessor_funs = if compact?, do: "", else: build_accessors(t, schema, ns, accessors?)
    build_body = build_encode_build(t, schema, ns, compact?)

    encode_funs =
      build_encode_top(
        schema.file_identifier,
        verify?,
        Keyword.get(opts, :exclude, []) != [],
        compact?
      )

    decode_at_wrapper = if compact?, do: "", else: build_decode_at_wrapper()

    json_top = if json?, do: build_json_top(), else: ""
    json_maps = if json?, do: build_json_maps(t, schema, ns, compact?), else: ""
    verify_funs = if verify?, do: build_verify_funs(t, schema, ns, compact?), else: ""
    required_check = build_required_check(t, compact?)
    file_id_funs = build_file_identifier_funs(schema.file_identifier)
    file_ext_funs = build_file_extension_funs(schema.file_extension)
    behaviour_decl = build_behaviour_decl(niceties)
    derives = build_derive_attrs(niceties)

    source = """
    defmodule #{module_name} do
      #{Flatbuf.Codegen.moduledoc(opts, "Generated from FlatBuffers table #{t.name}. Do not edit.")}

      alias #{inspect(wire_module)}, as: Wire
    #{behaviour_decl}#{file_id_funs}#{file_ext_funs}
    #{derives}  defstruct #{defstruct_fields}
      @type t :: #{type_spec}
    #{encode_funs}#{json_top}#{decode_at_wrapper}
    #{decode_at_fun}
      @doc "Build this table inside an existing builder. Returns `{builder, addr}`."
      def build(builder, value) when is_map(value) do
    #{required_check}#{build_body}  end
    #{if compact?, do: compact_build_vec(), else: ""}#{json_maps}#{verify_funs}
    #{accessor_funs}end
    """

    {module_atom, source}
  end

  defp build_decode_at_wrapper() do
    """

      @doc \"\"\"
      Decode a table at absolute position `pos` within `buf`.

      Takes the same `:max_depth` / `:budget` options as `decode/2`
      and raises `ArgumentError` when a limit is exceeded.
      \"\"\"
      @spec decode_at(binary(), non_neg_integer(), keyword()) :: t()
      def decode_at(buf, pos, opts \\\\ []) when is_list(opts) do
        Wire.with_limits(buf, opts, &decode_at(buf, pos, &1, &2))
      end
    """
  end

  defp build_decode_at_fun(t, schema) do
    # An empty table has nothing to read in decode_at; underscore the
    # params to avoid the "variable is unused" warning the compiler
    # would otherwise emit on the generated source.
    has_fields? = t.fields != []
    buf_param = if has_fields?, do: "buf", else: "_buf"
    pos_param = if has_fields?, do: "pos", else: "_pos"

    """
      @doc false
      def decode_at(#{buf_param}, #{pos_param}, depth, budget) do
        Wire.charge_table(depth, budget)

        %__MODULE__{
    #{build_decode_at(t, schema)}    }
      end
    """
  end

  # Compact flavor: the vtable is located once per table and every
  # field is read inline, in declaration order (the order the regular
  # output calls its per-field readers in, so both outputs fail on the
  # same field of a malformed buffer). The visit budget is an integer
  # threaded through: `decode_at/4` returns `{value, budget_left}`.
  # `decode_vec/6` reads a vector of this table without a closure per
  # vector field.
  defp build_compact_decode_at(t, schema, ns) do
    has_fields? = t.fields != []

    prelude =
      if has_fields? do
        depth =
          if Enum.any?(t.fields, &field_uses_depth?(&1.type)),
            do: "    depth = depth - 1\n",
            else: ""

        "    vt = pos - Wire.read_i32(buf, pos)\n    vs = Wire.read_u16(buf, vt)\n" <> depth
      else
        ""
      end

    indexed = Enum.with_index(t.fields)

    reads =
      Enum.map_join(indexed, "", fn {f, i} ->
        body = String.trim_trailing(compact_field_decode(f, schema, ns))

        if limited_field?(f.type),
          do: "    {v#{i}, budget} =\n#{body}\n\n",
          else: "    v#{i} =\n#{body}\n\n"
      end)

    fields = Enum.map_join(indexed, ", ", fn {f, i} -> "#{f.name}: v#{i}" end)

    """
      @doc false
      def decode_at(#{if has_fields?, do: "buf, pos", else: "_buf, _pos"}, depth, budget) do
        budget = Wire.charge_table(depth, budget)
    #{prelude}
    #{reads}    {%__MODULE__{#{fields}}, budget}
      end

      @doc false
      # Decode `count` tables whose uoffsets start at `pos`.
      def decode_vec(_buf, _pos, 0, _depth, budget, acc), do: {:lists.reverse(acc), budget}

      def decode_vec(buf, pos, count, depth, budget, acc) do
        {value, budget} = decode_at(buf, Wire.follow_uoffset(buf, pos), depth, budget)
        decode_vec(buf, pos + 4, count - 1, depth, budget, [value | acc])
      end
    """
  end

  # One field's read for the compact `decode_at/4`: an expression
  # yielding the value — or `{value, budget}` for the fields that can
  # visit further tables or iterate a vector.
  defp compact_field_decode(f, schema, ns) do
    slot = "Wire.vt_slot(buf, vt, vs, #{f.vtable_slot})"

    case f.type do
      {:table, fqn} ->
        """
              case #{slot} do
                0 -> {nil, budget}
                o -> #{fqn_to_module(fqn, ns)}.decode_at(buf, Wire.follow_uoffset(buf, pos + o), depth, budget)
              end
        """

      {:union, fqn} ->
        {u, _sz} = union_disc_info(fqn, schema)

        """
              case Wire.vt_slot(buf, vt, vs, #{f.vtable_slot - 2}) do
                0 -> {nil, budget}
                type_o ->
                  case #{slot} do
                    0 -> {nil, budget}
                    value_o ->
                      #{fqn_to_module(fqn, ns)}.decode_variant(
                        buf,
                        Wire.read_#{u}(buf, pos + type_o),
                        Wire.follow_uoffset(buf, pos + value_o),
                        depth,
                        budget
                      )
                  end
              end
        """

      {:vector, {:union, fqn}} ->
        {_u, sz} = union_disc_info(fqn, schema)

        """
              case Wire.vt_slot(buf, vt, vs, #{f.vtable_slot - 2}) do
                0 -> {[], budget}
                type_o ->
                  case #{slot} do
                    0 -> {[], budget}
                    value_o ->
                      types_abs = Wire.follow_uoffset(buf, pos + type_o)
                      values_abs = Wire.follow_uoffset(buf, pos + value_o)
                      count = Wire.read_vector_count(buf, types_abs)

                      if count == 0 do
                        {[], budget}
                      else
                        budget = Wire.charge(budget, count * #{sz + 4})
                        #{fqn_to_module(fqn, ns)}.decode_vec(buf, types_abs + 4, values_abs + 4, count, depth, budget, [])
                      end
                  end
              end
        """

      {:vector, inner} ->
        {elem_size, read} = compact_vector_read(inner, schema, ns)

        """
              case #{slot} do
                0 -> {[], budget}
                o ->
                  abs = Wire.follow_uoffset(buf, pos + o)
                  count = Wire.read_vector_count(buf, abs)

                  if count == 0 do
                    {[], budget}
                  else
                    budget = Wire.charge(budget, count * #{elem_size})
                    #{read}
                  end
              end
        """

      _inline_or_string ->
        f
        |> field_decode_body(schema, ns)
        |> String.replace("Wire.read_vtable_field(buf, pos, ", "Wire.vt_slot(buf, vt, vs, ")
    end
  end

  # `{element size, expression}` reading a whole vector at `abs` with
  # `count` elements: fixed-size elements are one sub-binary walked by
  # a per-kind (or per-struct) reader; strings and tables are walked
  # by position. The expression yields `{list, budget}`.
  defp compact_vector_read(inner, schema, ns) do
    case inner do
      {:scalar, kind} ->
        sz = Schema.scalar_size(kind)
        {sz, "{Wire.vec_#{kind}(binary_part(buf, abs + 4, count * #{sz})), budget}"}

      :string ->
        {4, "{Wire.vec_strings(buf, abs + 4, count), budget}"}

      {:enum, fqn} ->
        %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
        sz = Schema.scalar_size(u)

        {sz,
         "{Enum.map(Wire.vec_#{u}(binary_part(buf, abs + 4, count * #{sz})), &#{fqn_to_module(fqn, ns)}.from_value/1), budget}"}

      {:struct, fqn} ->
        %SchemaStruct{size: sz} = Schema.get(schema, fqn)
        # Padding after the last struct's last field is not read (see
        # `Flatbuf.Codegen.Struct.read_size/2`).
        slack = sz - Flatbuf.Codegen.Struct.read_size(inner, schema)
        bytes = if slack == 0, do: "count * #{sz}", else: "count * #{sz} - #{slack}"

        {sz,
         "{#{fqn_to_module(fqn, ns)}.decode_vec(binary_part(buf, abs + 4, #{bytes})), budget}"}

      {:table, fqn} ->
        {4, "#{fqn_to_module(fqn, ns)}.decode_vec(buf, abs + 4, count, depth, budget, [])"}
    end
  end

  defp compact_build_vec() do
    """

      @doc false
      # Build a list of this table in order; returns the addresses in
      # REVERSE order, the shape `Wire.offset_vector/2` consumes.
      def build_vec(b, [item | rest], addrs) do
        {b, addr} = build(b, item)
        build_vec(b, rest, [addr | addrs])
      end

      def build_vec(b, [], addrs), do: {b, addrs}
    """
  end

  defp build_json_maps(t, schema, ns, compact?) do
    to_json_map_body = build_to_json_map(t, schema, ns)
    from_json_map_body = build_from_json_map(t, schema, ns, compact?)
    always_emit_keys = always_emit_keys(t)

    """

      @doc false
      def __to_json_map__(value) when is_map(value) do
        Map.new([
    #{to_json_map_body}    ])
        |> Map.reject(fn {k, v} ->
          (v == nil or v == []) and k not in #{always_emit_keys}
        end)
      end

      @doc false
      def __from_json_map__(map) when is_map(map) do
        %__MODULE__{
    #{from_json_map_body}    }
      end
    """
  end

  defp build_verify_funs(t, schema, ns, compact?) do
    verify_body = build_verify_at(t, schema, ns, compact?)
    verify_top = build_verify_top()
    # Only field clauses consume the verifier's inline_size.
    inline_size_param = if t.fields != [], do: "inline_size", else: "_inline_size"

    """
    #{verify_top}
      @doc false
      def __verify_at__(_buf, _pos, 0, _budget), do: {:error, :depth_exceeded, []}

      def __verify_at__(buf, pos, #{if recurses?(t), do: "depth", else: "_depth"}, budget) do
        case Wire.verify_table_header(buf, pos, budget) do
          {:ok, _vt_pos, _vt_size, #{inline_size_param}} ->
    #{verify_body}
          {:error, reason} ->
            {:error, reason, []}
        end
      end
    """
  end

  # -----------------------------------------------------------------------
  # Defstruct / typespec
  # -----------------------------------------------------------------------

  defp build_defstruct(t, schema) do
    parts =
      Enum.map(t.fields, fn f ->
        d = default_value(f, schema)
        "#{f.name}: #{inspect(d)}"
      end)

    "[" <> Enum.join(parts, ", ") <> "]"
  end

  defp build_type_spec(t, schema, ns) do
    parts =
      Enum.map(t.fields, fn f ->
        "#{f.name}: #{type_for(f.type, schema, ns)}"
      end)

    "%__MODULE__{" <> Enum.join(parts, ", ") <> "}"
  end

  defp type_for({:scalar, :bool}, _, _ns), do: "boolean()"
  defp type_for({:scalar, k}, _, _ns) when k in [:f32, :f64], do: "float() | nil"
  defp type_for({:scalar, _}, _, _ns), do: "integer() | nil"
  defp type_for(:string, _, _ns), do: "String.t() | nil"
  defp type_for({:vector, inner}, schema, ns), do: "[#{type_for(inner, schema, ns)}]"
  defp type_for({:enum, fqn}, _, ns), do: fqn_to_module(fqn, ns) <> ".t() | nil"
  defp type_for({:struct, fqn}, _, ns), do: fqn_to_module(fqn, ns) <> ".t() | nil"
  defp type_for({:table, fqn}, _, ns), do: fqn_to_module(fqn, ns) <> ".t() | nil"
  defp type_for({:union, fqn}, _, ns), do: fqn_to_module(fqn, ns) <> ".t()"

  # -----------------------------------------------------------------------
  # Defaults
  # -----------------------------------------------------------------------

  # The default value used in the defstruct and as the missing-field default
  # when decoding. The default *value* (after unwrapping the parser's literal
  # tuple) is what we surface to user code.
  defp default_value(f, schema) do
    case {f.type, f.default} do
      {{:scalar, kind}, nil} -> Schema.scalar_default(kind)
      # `= null` marks the field optional. Until we wire full presence
      # tracking through the decoder, treat it as "absent default":
      # the struct field is nil and our JSON output omits it (matching
      # flatc's behavior for missing optional scalars).
      {{:scalar, _}, :null} -> nil
      {{:scalar, _}, {:int, n}} -> n
      {{:scalar, _}, {:float, f}} -> f
      {{:scalar, _}, {:bool, b}} -> b
      {{:enum, fqn}, nil} -> default_enum_value(fqn, schema)
      {{:enum, _}, :null} -> nil
      {{:enum, fqn}, {:ident, name}} -> explicit_enum_default(fqn, name, schema)
      {{:enum, fqn}, {:int, n}} -> int_enum_default(fqn, n, schema)
      {:string, _} -> nil
      {{:vector, _}, _} -> []
      {{:table, _}, _} -> nil
      {{:struct, _}, _} -> nil
      {{:union, _}, _} -> nil
    end
  end

  defp default_enum_value(fqn, schema) do
    case Schema.get(schema, fqn) do
      %SchemaEnum{bit_flags?: true} -> []
      %SchemaEnum{variants: [{name, _} | _]} -> name
      %SchemaEnum{variants: []} -> nil
    end
  end

  defp explicit_enum_default(fqn, name, schema) do
    atom = resolve_enum_ident(fqn, name, schema)

    case Schema.get(schema, fqn) do
      %SchemaEnum{bit_flags?: true} -> [atom]
      _ -> atom
    end
  end

  defp int_enum_default(fqn, n, schema) do
    case Schema.get(schema, fqn) do
      %SchemaEnum{bit_flags?: true} ->
        # Decompose into flag list using the same logic the runtime decoder will.
        import Bitwise
        %SchemaEnum{variants: vs} = Schema.get(schema, fqn)
        for {atom, v} <- vs, v != 0 and (n &&& v) == v, do: atom

      _ ->
        int_to_enum_atom(fqn, n, schema)
    end
  end

  # Compile-time computation of the integer that corresponds to a
  # decoded default for an enum field. Used as the `default` arg to
  # Wire.add_field_scalar; the runtime compares value/1's result
  # against this and omits the field when they match.
  defp enum_default_int(%SchemaEnum{bit_flags?: true, variants: vs}, default)
       when is_list(default) do
    import Bitwise

    Enum.reduce(default, 0, fn atom, acc ->
      case Enum.find(vs, fn {n, _} -> n == atom end) do
        {_, v} -> bor(acc, v)
        nil -> acc
      end
    end)
  end

  defp enum_default_int(%SchemaEnum{variants: vs}, default) do
    case Enum.find(vs, fn {n, _} -> n == default end) do
      {_, v} -> v
      nil -> 0
    end
  end

  defp resolve_enum_ident(fqn, name, schema) do
    %SchemaEnum{variants: variants} = Schema.get(schema, fqn)
    atom = String.to_atom(name)

    case Enum.find(variants, fn {n, _} -> n == atom end) do
      {n, _} -> n
      nil -> raise "unknown enum variant #{name} for #{fqn}"
    end
  end

  defp int_to_enum_atom(fqn, n, schema) do
    %SchemaEnum{variants: variants} = Schema.get(schema, fqn)

    case Enum.find(variants, fn {_, v} -> v == n end) do
      {atom, _} -> atom
      nil -> n
    end
  end

  # -----------------------------------------------------------------------
  # Decode
  # -----------------------------------------------------------------------

  defp build_decode_at(t, _schema) do
    t.fields
    |> Enum.map_join("", fn f ->
      if limited_field?(f.type) do
        "      #{f.name}: decode_field_#{f.name}(buf, pos, depth - 1, budget),\n"
      else
        "      #{f.name}: decode_field_#{f.name}(buf, pos),\n"
      end
    end)
    |> trim_trailing_comma()
  end

  # Fields whose decode can visit further tables or iterate a vector
  # take the `(depth, budget)` pair so the decode limits apply; plain
  # inline fields (scalars, enums, structs) and strings are O(1) and
  # keep the two-argument reader.
  defp limited_field?({:table, _}), do: true
  defp limited_field?({:union, _}), do: true
  defp limited_field?({:vector, _}), do: true
  defp limited_field?(_), do: false

  # Whether a limited field's reader actually consumes `depth` (only
  # the ones that can reach another table do); the rest underscore it.
  defp field_uses_depth?({:vector, inner}), do: field_uses_depth?(inner)
  defp field_uses_depth?({:table, _}), do: true
  defp field_uses_depth?({:union, _}), do: true
  defp field_uses_depth?(_), do: false

  defp build_accessors(t, schema, ns, accessors?) do
    per_field =
      Enum.map_join(t.fields, "\n", fn f ->
        field_decoder(f, schema, ns, accessors?) <>
          if accessors? do
            nested_flatbuffer_accessor(f, schema, t, ns) <>
              keyed_lookup_accessor(f, schema, ns)
          else
            ""
          end
      end)

    per_field <> if(accessors?, do: key_introspection(t, schema), else: "")
  end

  # If this table has a `(key)`-marked field, expose:
  #
  # * `__flatbuf__(:key_field)` — the field's atom name.
  # * `__key_at__(buf, pos)` — read the key value at a given table
  #   position; used by `Wire.binary_search_offset_vector/5`.
  defp key_introspection(t, schema) do
    case Enum.find(t.fields, fn f -> Map.get(f.attributes, :key, false) end) do
      nil ->
        ""

      f ->
        """

          @doc false
          def __flatbuf__(:key_field), do: #{inspect(f.name)}

          @doc \"Read the table's key field (#{f.name}) at the given position.\"
          def __key_at__(buf, pos), do: decode_field_#{f.name}(buf, pos)
        #{enum_key_order(f, schema)}\
        """
    end
  end

  # A vector keyed by an enum field is ordered by the enum's integer
  # value (that is what every FlatBuffers writer sorts by), so the
  # binary search has to compare integers too — not the variant atoms
  # `__key_at__/2` returns, whose order is alphabetical.
  defp enum_key_order(%{type: {:enum, fqn}} = f, schema) do
    %SchemaEnum{underlying_type: u} = enum = Schema.get(schema, fqn)

    """

      @doc false
      def __key_order_at__(buf, pos) do
        case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
          0 -> #{enum_default_int(enum, default_value(f, schema))}
          o -> Wire.read_#{u}(buf, pos + o)
        end
      end
    """
  end

  defp enum_key_order(_f, _schema), do: ""

  # For each `[KeyedTable]` field on this table, emit a
  # `find_<field>_by_<key>(buf, table_pos, target)` helper that binary
  # -searches the (sorted-by-key) vector and returns the matching
  # table's `decode_at/2` result, or `nil`.
  defp keyed_lookup_accessor(f, schema, ns) do
    with {:vector, {:table, fqn}} <- f.type,
         %Table{} = inner <- Schema.get(schema, fqn),
         key_field when not is_nil(key_field) <-
           Enum.find(inner.fields, fn kf -> Map.get(kf.attributes, :key, false) end) do
      mod = fqn_to_module(fqn, ns)

      # Enum keys are searched by integer value; see `enum_key_order/2`.
      {target, key_fn} =
        case key_field.type do
          {:enum, enum_fqn} ->
            {"#{fqn_to_module(enum_fqn, ns)}.value(target)", "__key_order_at__"}

          _ ->
            {"target", "__key_at__"}
        end

      """

        @doc \"Binary-search `#{f.name}` for the entry with `#{key_field.name} == target`. Returns the matching #{mod} struct or `nil`.\"
        def find_#{f.name}_by_#{key_field.name}(buf, pos, target) do
          case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
            0 ->
              nil

            o ->
              vec_pos = Wire.follow_uoffset(buf, pos + o)
              count = Wire.read_vector_count(buf, vec_pos)

              case Wire.binary_search_offset_vector(buf, vec_pos, count, #{target}, &#{mod}.#{key_fn}/2) do
                nil -> nil
                table_pos -> #{mod}.decode_at(buf, table_pos)
              end
          end
        end
      """
    else
      _ -> ""
    end
  end

  # If a field is `[ubyte] (nested_flatbuffer: "Type")`, emit an extra
  # `<field>_as_<short_type>(buf, pos)` accessor that grabs the byte
  # vector as a contiguous binary slice and decodes it as the named
  # type. Returns `{:ok, struct} | {:error, reason}` or `nil` if the
  # field is absent.
  defp nested_flatbuffer_accessor(f, schema, t, ns) do
    with {:vector, {:scalar, :u8}} <- f.type,
         name when is_binary(name) <- Map.get(f.attributes, :nested_flatbuffer),
         fqn when is_binary(fqn) <- resolve_nested_type(name, t.namespace, schema) do
      mod = fqn_to_module(fqn, ns)
      short = fqn |> String.split(".") |> List.last() |> Macro.underscore()

      """
        @doc \"Decode the `#{f.name}` byte vector as a `#{fqn}` buffer.\"
        def #{f.name}_as_#{short}(buf, pos) do
          case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
            0 ->
              nil

            o ->
              vec_pos = Wire.follow_uoffset(buf, pos + o)
              count = Wire.read_vector_count(buf, vec_pos)
              bytes = binary_part(buf, vec_pos + 4, count)
              #{mod}.decode(bytes)
          end
        end
      """
    else
      _ -> ""
    end
  end

  # Resolve a name (possibly unqualified or dotted) against the
  # schema's types by walking up the field's containing namespace —
  # same logic as Resolver.lookup_name/3, duplicated to keep codegen
  # self-contained.
  defp resolve_nested_type(name, ns, schema) do
    candidates =
      cond do
        is_nil(ns) -> [name]
        String.contains?(name, ".") -> [name | ns_walk(ns, name)]
        true -> ns_walk(ns, name) ++ [name]
      end

    Enum.find(candidates, fn fqn -> Map.has_key?(schema.types, fqn) end)
  end

  defp ns_walk(ns, name) do
    parts = String.split(ns, ".")

    for i <- length(parts)..1//-1 do
      (Enum.take(parts, i) ++ [name]) |> Enum.join(".")
    end
  end

  # With accessors enabled every field reader is public API: plain
  # fields as `decode_field_<name>/2`; limited fields additionally get a
  # `/2` wrapper that sets up fresh default limits around the internal
  # `/4` reader. Without accessors the readers are private and the
  # wrappers are not emitted.
  defp field_decoder(f, schema, ns, accessors?) do
    body = field_decode_body(f, schema, ns)
    def_kw = if accessors?, do: "def", else: "defp"

    doc =
      "  @doc \"Read field `#{f.name}` from a table at position `pos`. Returns the field value or its default.\"\n"

    if limited_field?(f.type) do
      depth_param = if field_uses_depth?(f.type), do: "depth", else: "_depth"

      wrapper =
        if accessors? do
          """
          #{doc}  def decode_field_#{f.name}(buf, pos) do
              Wire.with_limits(buf, [], &decode_field_#{f.name}(buf, pos, &1, &2))
            end

            @doc false
          """
        else
          ""
        end

      """
      #{wrapper}  #{def_kw} decode_field_#{f.name}(buf, pos, #{depth_param}, budget) do
      #{body}  end
      """
    else
      """
      #{if accessors?, do: doc, else: ""}  #{def_kw} decode_field_#{f.name}(buf, pos) do
      #{body}  end
      """
    end
  end

  defp field_decode_body(f, schema, ns) do
    case f.type do
      {:union, fqn} ->
        # Union fields use two adjacent vtable slots: discriminator
        # (the union's underlying type, u8 unless declared otherwise)
        # at `vtable_slot - 2`, value (uoffset) at `vtable_slot`. This
        # matches both the auto-expanded case (slot allocated as the
        # higher of a pair) and the explicit-id case (where the schema's
        # `(id: N)` refers to the value slot).
        disc_slot = f.vtable_slot - 2
        {u, _sz} = union_disc_info(fqn, schema)

        """
              case Wire.read_vtable_field(buf, pos, #{disc_slot}) do
                0 -> nil
                type_o ->
                  case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                    0 -> nil
                    value_o ->
                      disc = Wire.read_#{u}(buf, pos + type_o)
                      abs_pos = Wire.follow_uoffset(buf, pos + value_o)
                      #{fqn_to_module(fqn, ns)}.decode_variant(buf, disc, abs_pos, depth, budget)
                  end
              end
        """
        |> String.trim_trailing()
        |> Kernel.<>("\n")

      {:vector, {:union, fqn}} ->
        # Vectors of unions are stored as two parallel vectors in the
        # vtable: a vector of underlying-typed discriminators (u8
        # unless declared otherwise) at `vtable_slot - 2` and a
        # `[uoffset]` of variant values at `vtable_slot`. A NONE
        # (discriminator 0) element decodes to nil without touching
        # its value slot — flatc's verifier deliberately leaves that
        # slot uninspected, so its bytes are not to be trusted.
        disc_slot = f.vtable_slot - 2
        {u, sz} = union_disc_info(fqn, schema)

        """
              case Wire.read_vtable_field(buf, pos, #{disc_slot}) do
                0 -> []
                type_o ->
                  case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                    0 -> []
                    value_o ->
                      types_abs = Wire.follow_uoffset(buf, pos + type_o)
                      values_abs = Wire.follow_uoffset(buf, pos + value_o)
                      count = Wire.read_vector_count(buf, types_abs)
                      if count == 0 do
                        []
                      else
                        Wire.charge(budget, count * #{sz + 4})

                        for i <- 0..(count - 1) do
                          case Wire.read_#{u}(buf, Wire.vector_elem_pos(types_abs, i, #{sz})) do
                            0 ->
                              nil

                            disc ->
                              elem_pos = Wire.vector_elem_pos(values_abs, i, 4)
                              abs_pos = Wire.follow_uoffset(buf, elem_pos)
                              #{fqn_to_module(fqn, ns)}.decode_variant(buf, disc, abs_pos, depth, budget)
                          end
                        end
                      end
                  end
              end
        """
        |> String.trim_trailing()
        |> Kernel.<>("\n")

      _ ->
        default = default_value(f, schema)
        default_lit = inspect(default)

        read_expr =
          case f.type do
            {:scalar, kind} ->
              "Wire.read_#{kind}(buf, pos + o)"

            :string ->
              "Wire.read_string_at(buf, Wire.follow_uoffset(buf, pos + o))"

            {:vector, inner} ->
              decode_vector_expr(inner, schema, ns)

            {:enum, fqn} ->
              %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
              "#{fqn_to_module(fqn, ns)}.from_value(Wire.read_#{u}(buf, pos + o))"

            {:struct, fqn} ->
              "#{fqn_to_module(fqn, ns)}.decode_at(buf, pos + o)"

            {:table, fqn} ->
              "#{fqn_to_module(fqn, ns)}.decode_at(buf, Wire.follow_uoffset(buf, pos + o), depth, budget)"
          end

        "      case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do\n        0 -> #{default_lit}\n        o -> #{read_expr}\n      end\n"
    end
  end

  defp decode_vector_expr(inner, schema, ns) do
    {elem_size, _elem_align, read_elem} =
      case inner do
        {:scalar, kind} ->
          sz = Schema.scalar_size(kind)
          {sz, sz, "Wire.read_#{kind}(buf, Wire.vector_elem_pos(abs, i, #{sz}))"}

        :string ->
          {4, 4,
           "Wire.read_string_at(buf, Wire.follow_uoffset(buf, Wire.vector_elem_pos(abs, i, 4)))"}

        {:enum, fqn} ->
          %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
          sz = Schema.scalar_size(u)

          {sz, sz,
           "#{fqn_to_module(fqn, ns)}.from_value(Wire.read_#{u}(buf, Wire.vector_elem_pos(abs, i, #{sz})))"}

        {:struct, fqn} ->
          %SchemaStruct{size: sz, align: al} = Schema.get(schema, fqn)

          {sz, al,
           "#{fqn_to_module(fqn, ns)}.decode_at(buf, Wire.vector_elem_pos(abs, i, #{sz}))"}

        {:table, fqn} ->
          {4, 4,
           "#{fqn_to_module(fqn, ns)}.decode_at(buf, Wire.follow_uoffset(buf, Wire.vector_elem_pos(abs, i, 4)), depth, budget)"}

        {:union, _fqn} ->
          # Unreachable: vectors of unions take the dedicated
          # parallel-vector decode path before generic vector handling.
          # This clause only keeps the type dispatch total.
          {4, 4, "nil"}
      end

    """
    (
              abs = Wire.follow_uoffset(buf, pos + o)
              count = Wire.read_vector_count(buf, abs)
              if count == 0 do
                []
              else
                Wire.charge(budget, count * #{elem_size})

                for i <- 0..(count - 1) do
                  #{read_elem}
                end
              end
            )
    """
    |> String.trim_trailing()
  end

  # -----------------------------------------------------------------------
  # Encode (top-level)
  # -----------------------------------------------------------------------

  defp build_encode_top(file_id, verify?, excludes?, compact?) do
    # The compact flavor threads the budget as an integer:
    # `decode_at/4` returns `{value, budget_left}`.
    decode_root =
      if compact? do
        """
        {depth, budget} = Wire.decode_limits(buf, opts)

            try do
              {value, _budget} = decode_at(buf, Wire.root_table_pos(buf), depth, budget)
              {:ok, value}
        """
      else
        """
        {depth, budget} = Wire.limits(buf, opts)

            try do
              {:ok, decode_at(buf, Wire.root_table_pos(buf), depth, budget)}
        """
      end
      |> String.trim_trailing()

    # With tables excluded (single-module `:exclude`), a union value
    # naming one of them is one more tagged encode error.
    excluded_catch =
      if excludes?, do: "\n      {:excluded_union_member, _} = err -> {:error, err}", else: ""

    verify_hint =
      if verify?, do: " For\n  untrusted input, call `verify/2` first.", else: ""

    finish_opts =
      case file_id do
        nil -> "[]"
        id -> "[file_identifier: #{inspect(id)}]"
      end

    sp_finish_opts =
      case file_id do
        nil -> "[size_prefix: true]"
        id -> "[size_prefix: true, file_identifier: #{inspect(id)}]"
      end

    """

      @doc \"\"\"
      Decode a buffer whose root is this table.

      Returns `{:ok, t()}` on success or `{:error, {:malformed_buffer, exception}}`
      if the buffer is truncated or has out-of-range offsets. Other
      exceptions (programmer bugs in the caller, etc.) propagate.#{verify_hint}

      Decoding is bounded so a small hostile buffer cannot demand
      unbounded work (FlatBuffers offsets may legally point many times
      at one shared subtree):

      ## Options

        * `:max_depth` — how many levels of nested tables to follow
          before failing with `{:error, :depth_exceeded}` (default: 64).
        * `:budget` — how much data the decode may visit before failing
          with `{:error, :budget_exceeded}`, in bytes: each table
          visited costs 4, each vector element its size in bytes.
          Defaults to the buffer's byte size (at least 1024), which a
          buffer that shares no subtrees cannot exceed. Pass an integer
          or `:infinity`.
      \"\"\"
      @spec decode(binary(), keyword()) :: {:ok, t()} | {:error, term()}
      def decode(buf, opts \\\\ []) when is_binary(buf) and is_list(opts) do
        #{decode_root}
        rescue
          e in [MatchError, ArgumentError, FunctionClauseError] ->
            {:error, {:malformed_buffer, e}}
        catch
          {:flatbuf_limit, reason} -> {:error, reason}
        end
      end

      @doc \"\"\"
      Decode a size-prefixed buffer whose root is this table.

      The leading 4-byte little-endian size is stripped; the remainder is
      decoded as a standard buffer. Takes the same options as `decode/2`.
      \"\"\"
      @spec decode_size_prefixed(binary(), keyword()) :: {:ok, t()} | {:error, term()}
      def decode_size_prefixed(buf, opts \\\\ [])

      def decode_size_prefixed(<<size::little-32, rest::binary>>, opts) when byte_size(rest) >= size do
        decode(binary_part(rest, 0, size), opts)
      end

      def decode_size_prefixed(buf, _opts) when is_binary(buf) do
        {:error, :truncated_size_prefix}
      end

      @doc \"\"\"
      Encode a value to a complete buffer with this table as the root.

      Never raises: a missing required field, an out-of-range or
      wrong-typed scalar, or any other malformed input map comes back
      as `{:error, reason}`. Scalar/required problems carry a precise
      tagged reason (`{:invalid_scalar, ...}`, `{:flatbuf_required, ...}`);
      other structural mistakes (a bad enum/union variant, a non-list
      where a vector is expected) come back as
      `{:error, {:invalid_input, exception}}`.
      \"\"\"
      @spec encode(t() | map()) :: {:ok, binary()} | {:error, term()}
      def encode(value) when is_map(value) do
        try do
          builder = Wire.new_builder()
          {builder, root_addr} = build(builder, value)
          builder = Wire.finish(builder, root_addr, #{finish_opts})
          {:ok, Wire.to_binary(builder)}
        rescue
          e in [FunctionClauseError, CaseClauseError, ArgumentError, KeyError] ->
            {:error, {:invalid_input, e}}
        catch
          {:flatbuf_required, _} = err -> {:error, err}
          {:scalar_out_of_range, _, _, _} = err -> {:error, err}
          {:invalid_scalar, _, _, _} = err -> {:error, err}#{excluded_catch}
        end
      end

      @doc \"Encode the value with a leading 4-byte size prefix. See `encode/1`.\"
      @spec encode_size_prefixed(t() | map()) :: {:ok, binary()} | {:error, term()}
      def encode_size_prefixed(value) when is_map(value) do
        try do
          builder = Wire.new_builder()
          {builder, root_addr} = build(builder, value)
          builder = Wire.finish(builder, root_addr, #{sp_finish_opts})
          {:ok, Wire.to_binary(builder)}
        rescue
          e in [FunctionClauseError, CaseClauseError, ArgumentError, KeyError] ->
            {:error, {:invalid_input, e}}
        catch
          {:flatbuf_required, _} = err -> {:error, err}
          {:scalar_out_of_range, _, _, _} = err -> {:error, err}
          {:invalid_scalar, _, _, _} = err -> {:error, err}#{excluded_catch}
        end
      end
    """
  end

  defp build_json_top() do
    """

      @doc \"Encode this table as a JSON string (flatc-compatible shape).\"
      @spec to_json(t() | map()) :: binary()
      def to_json(value) when is_map(value) do
        value |> __to_json_map__() |> JSON.encode!() |> IO.iodata_to_binary()
      end

      @doc \"Decode a JSON string into this table's struct.\"
      @spec from_json(binary()) :: {:ok, t()} | {:error, term()}
      def from_json(json) when is_binary(json) do
        case JSON.decode(json) do
          {:ok, map} -> {:ok, __from_json_map__(map)}
          err -> err
        end
      end
    """
  end

  defp build_verify_top() do
    """

      @doc \"\"\"
      Structurally verify a buffer claimed to be this table.

      Checks every offset is within the buffer, vtables are well-formed,
      strings have their null terminator, vectors don't claim to extend
      past the buffer, required fields are present, and sub-tables are
      recursively verified up to `:max_depth` levels deep and
      a total visit `:budget`. Returns `:ok`
      on success, `{:error, reason, path}` on the first problem
      encountered.

      `path` is a root-first list locating the failing field: field
      atoms, vector indices (integers), and union variant atoms. The
      path starts at this table's first field — the root table itself
      contributes no leading segment. Failures detected before any
      field is reached (buffer too small, bad root offset, bad vtable)
      carry the empty path `[]`.

      ## Options

        * `:max_depth` — how many levels of nested tables/union values
          to follow before failing with reason `:depth_exceeded`
          (default: 64).
        * `:budget` — how much data the verifier may visit before
          failing with reason `:budget_exceeded`, in bytes: each table
          visited costs 4, each element of a vector of strings, tables,
          or unions its size in bytes. Defaults to the buffer's byte
          size (at least 1024), which a buffer that shares no subtrees
          cannot exceed. Pass an integer or `:infinity`.
      \"\"\"
      @spec verify(binary(), keyword()) ::
              :ok | {:error, term(), [atom() | non_neg_integer()]}
      def verify(buf, opts \\\\ []) when is_binary(buf) and is_list(opts) do
        {max_depth, budget} = Wire.limits(buf, opts)

        with :ok <- Wire.verify_size(buf, 4),
             {:ok, root_pos} <- Wire.verify_follow_uoffset(buf, 0) do
          __verify_at__(buf, root_pos, max_depth, budget)
        else
          {:error, reason} -> {:error, reason, []}
        end
      end

      @doc \"\"\"
      Verify a size-prefixed buffer claimed to be this table.

      Validates the leading u32 size, then runs `verify/2` on the body
      (same options, same `:ok | {:error, reason, path}` contract).
      Bytes beyond the declared size are ignored, mirroring
      `decode_size_prefixed/1` — size-prefixed framing exists so several
      buffers can share one stream, so trailing bytes are the next
      message, not corruption.
      \"\"\"
      @spec verify_size_prefixed(binary(), keyword()) ::
              :ok | {:error, term(), [atom() | non_neg_integer()]}
      def verify_size_prefixed(buf, opts \\\\ [])

      def verify_size_prefixed(<<size::little-32, rest::binary>>, opts)
          when byte_size(rest) >= size do
        verify(binary_part(rest, 0, size), opts)
      end

      def verify_size_prefixed(<<size::little-32, rest::binary>>, _opts) do
        {:error, {:size_prefix_mismatch, size, byte_size(rest)}, []}
      end

      def verify_size_prefixed(buf, _opts) when is_binary(buf) do
        {:error, {:buffer_too_small, 4}, []}
      end
    """
  end

  # -----------------------------------------------------------------------
  # Niceties: opt-in behaviour and protocol derives
  # -----------------------------------------------------------------------

  defp build_behaviour_decl(niceties) do
    if :behaviour in niceties do
      "\n  @behaviour Flatbuf.Table\n"
    else
      ""
    end
  end

  # Jason.Encoder is derived on the table struct itself, which fits the
  # decoded-shape (atoms + scalars + nested structs) cleanly. Users who
  # want flatc-shaped JSON instead use `to_json/1`.
  defp build_derive_attrs(niceties) do
    if :jason in niceties do
      "  @derive Jason.Encoder\n  "
    else
      ""
    end
  end

  # -----------------------------------------------------------------------
  # File identifier
  # -----------------------------------------------------------------------

  defp build_file_identifier_funs(nil), do: ""

  defp build_file_identifier_funs(id) when is_binary(id) do
    """

      @doc \"\"\"
      The 4-byte `file_identifier` this schema declares. Generated tables
      with a `file_identifier` write it into the buffer header during
      `encode/1`; callers can compare it against the bytes at offset 4
      (or 8 for size-prefixed buffers) to disambiguate union-of-roots.
      \"\"\"
      @spec file_identifier() :: binary()
      def file_identifier, do: #{inspect(id)}
    """
  end

  # Mirrors `file_identifier/0`: emitted only when the schema declares
  # a `file_extension`, absent otherwise. Purely informational — the
  # extension never appears on the wire; it's the conventional file
  # suffix for buffers of this schema (flatc uses it to name `--binary`
  # output, defaulting to ".bin").
  defp build_file_extension_funs(nil), do: ""

  defp build_file_extension_funs(ext) when is_binary(ext) do
    """

      @doc \"\"\"
      The `file_extension` this schema declares: the conventional file
      suffix (without the dot) for buffers rooted in this schema. It is
      metadata only and never written into the buffer.
      \"\"\"
      @spec file_extension() :: binary()
      def file_extension, do: #{inspect(ext)}
    """
  end

  # -----------------------------------------------------------------------
  # Required-field enforcement (encode side)
  # -----------------------------------------------------------------------

  # Required fields fail-fast at the top of `build/2`. Throwing a known
  # tag here is what `encode/1` catches above to translate the failure
  # into an `{:error, _}` return tuple.
  # Emit an `Enum.sort_by` expression for a list of `fqn` table
  # structs, sorted by the table's `(key)` field. If `fqn` has no key
  # field, the list is left as-is (no-op).
  #
  # The sort key is the value that ends up on the wire: an element
  # that leaves the key out is written with (and so must sort as) the
  # field's default, and an enum key sorts by its integer value, not
  # by the atom's spelling.
  defp sort_by_key_step(fqn, schema, ns) do
    case Schema.get(schema, fqn) do
      %Table{fields: fields} ->
        case Enum.find(fields, fn f -> Map.get(f.attributes, :key, false) end) do
          nil ->
            "list"

          %{name: key_name} = f ->
            default = inspect(default_value(f, schema))
            lookup = "Map.get(item, #{inspect(key_name)}, #{default})"

            key =
              case f.type do
                {:scalar, _} when f.default != :null ->
                  lookup

                {:enum, enum_fqn} when f.default != :null ->
                  "#{fqn_to_module(enum_fqn, ns)}.value(#{lookup})"

                _ ->
                  "Map.get(item, #{inspect(key_name)})"
              end

            "Enum.sort_by(list, fn item -> #{key} end)"
        end

      _ ->
        "list"
    end
  end

  defp build_required_check(%Table{fields: fields}, compact?) do
    # A field that is both `required` and `deprecated` is not enforced:
    # the encoder never writes deprecated slots, so demanding a value
    # we'd then throw away would make the table impossible to encode.
    # flatc's generated code drops the required check together with
    # the field.
    required =
      fields
      |> reject_deprecated()
      |> Enum.filter(fn f ->
        Map.get(f.attributes, :required) == true and field_can_be_required?(f.type)
      end)

    case required do
      [] ->
        ""

      _ when compact? ->
        Enum.map_join(required, "", fn f ->
          "    if Map.get(value, #{inspect(f.name)}) == nil, do: throw({:flatbuf_required, #{inspect(f.name)}})\n"
        end)

      _ ->
        names = Enum.map(required, & &1.name)

        """
            Enum.each(#{inspect(names)}, fn name ->
              case Map.get(value, name) do
                nil -> throw({:flatbuf_required, name})
                _ -> :ok
              end
            end)
        """
    end
  end

  # `required` is only meaningful for fields that occupy a uoffset slot;
  # the parser/resolver should already reject `required` on scalars but
  # we filter defensively so a stray attribute doesn't generate dead code.
  defp field_can_be_required?(:string), do: true
  defp field_can_be_required?({:vector, _}), do: true
  defp field_can_be_required?({:table, _}), do: true
  defp field_can_be_required?({:union, _}), do: true
  defp field_can_be_required?({:struct, _}), do: true
  defp field_can_be_required?(_), do: false

  # -----------------------------------------------------------------------
  # Encode (build into existing builder)
  # -----------------------------------------------------------------------

  defp reject_deprecated(fields) do
    Enum.reject(fields, &Map.get(&1.attributes, :deprecated, false))
  end

  defp build_encode_build(t, schema, ns, compact?) do
    # `(deprecated)` fields are skipped on the encode side and still
    # accepted on the decode side, matching flatc's generated
    # builders, which emit no setter for them. The remaining fields
    # keep their id-derived vtable slots, so the deprecated slot stays
    # reserved on the wire — it's simply never written.
    live = %{t | fields: reject_deprecated(t.fields)}
    {prelude_lines, addrs_per_field} = build_subobject_prelude(live, schema, ns, compact?)
    field_add_lines = build_field_adds(live, schema, addrs_per_field, ns, compact?)

    if compact? and live.fields == [] do
      "    Wire.empty_table(builder)\n"
    else
      """
          b = builder
      #{prelude_lines}    b = Wire.start_table(b)
      #{field_add_lines}    Wire.end_table(b)
      """
    end
  end

  # For each field that references a sub-object (string/vector/sub-table),
  # emit code that builds it and stores its addr into a local variable.
  defp build_subobject_prelude(t, schema, ns, compact?) do
    {lines, addrs} =
      Enum.map_reduce(t.fields, %{}, fn f, acc ->
        case build_subobject_for_field(f, schema, ns, compact?) do
          nil ->
            {"", acc}

          {addr_var, line} ->
            {line, Map.put(acc, f.name, addr_var)}
        end
      end)

    {Enum.join(lines), addrs}
  end

  defp build_subobject_for_field(f, schema, ns, compact?) do
    var = "addr_#{f.name}"
    field_lookup = "Map.get(value, #{inspect(f.name)})"

    case f.type do
      :string ->
        # `(shared)` routes through create_shared_string, which dedups
        # identical strings within a single buffer via the builder's
        # string_cache.
        create_fn =
          if Map.get(f.attributes, :shared, false) do
            "Wire.create_shared_string"
          else
            "Wire.create_string"
          end

        line = """
            {b, #{var}} =
              case #{field_lookup} do
                nil -> {b, nil}
                s when is_binary(s) -> #{create_fn}(b, s)
              end
        """

        {var, line}

      {:vector, {:union, fqn}} ->
        # Two locals: the type vector's addr and the value vector's.
        types_var = "addr_#{f.name}_types"
        mod = fqn_to_module(fqn, ns)
        {u, sz} = union_disc_info(fqn, schema)

        line = """
            {b, #{types_var}, #{var}} =
              case #{field_lookup} do
                nil ->
                  {b, nil, nil}

                list when is_list(list) ->
                  {pairs, b} =
                    Enum.map_reduce(list, b, fn item, acc ->
                      case item do
                        nil ->
                          {{0, nil}, acc}

                        {variant_atom, variant_value} ->
                          {acc2, addr} = #{mod}.build_variant(acc, variant_atom, variant_value)
                          disc = #{mod}.discriminator(variant_atom)
                          {{disc, addr}, acc2}
                      end
                    end)

                  discs = Enum.map(pairs, &elem(&1, 0))
                  addrs = Enum.map(pairs, &elem(&1, 1))
                  #{union_vector_write(f, u, sz, compact?)}
                  {b, types_addr, vals_addr}
              end
        """

        {{:union_vec, types_var, var}, line}

      {:vector, inner} when compact? ->
        {var, compact_vector_prelude(f, var, field_lookup, inner, schema, ns)}

      {:vector, inner} ->
        line = build_vector_prelude(f, var, field_lookup, inner, schema, ns)
        {var, line}

      {:table, fqn} ->
        line = """
            {b, #{var}} =
              case #{field_lookup} do
                nil -> {b, nil}
                v -> #{fqn_to_module(fqn, ns)}.build(b, v)
              end
        """

        {var, line}

      {:union, fqn} ->
        # Two locals: the discriminator and the variant value's addr.
        disc_var = "disc_#{f.name}"

        line = """
            {b, #{disc_var}, #{var}} =
              case #{field_lookup} do
                nil ->
                  {b, 0, nil}

                {variant_atom, variant_value} ->
                  {b2, addr} = #{fqn_to_module(fqn, ns)}.build_variant(b, variant_atom, variant_value)
                  {b2, #{fqn_to_module(fqn, ns)}.discriminator(variant_atom), addr}
              end
        """

        {var, line}

      _ ->
        nil
    end
  end

  defp union_vector_write(_f, u, sz, false) do
    "{b, vals_addr} = Wire.create_offset_vector(b, addrs)\n" <>
      "{b, types_addr} = Wire.create_scalar_vector(b, discs, #{sz}, #{sz}, &Wire.push_#{u}/2)"
  end

  defp union_vector_write(f, u, sz, true) do
    "{b, vals_addr} = Wire.union_offset_vector(b, :lists.reverse(addrs))\n" <>
      "{b, types_addr} = Wire.create_vector(b, Wire.pack_#{u}(discs, #{inspect(f.name)}, <<>>), length(discs), #{sz}, #{sz})"
  end

  # Compact flavor: the body of a vector of fixed-size elements is
  # packed into one binary (validating as it goes) and written in one
  # step; strings and tables are written by a recursive helper instead
  # of a closure per field.
  defp compact_vector_prelude(f, var, field_lookup, inner, schema, ns) do
    force = force_align(f)
    name = inspect(f.name)

    write =
      case inner do
        {:scalar, kind} ->
          sz = Schema.scalar_size(kind)

          "Wire.create_vector(b, Wire.pack_#{kind}(list, #{name}, <<>>), length(list), #{sz}, #{max(sz, force)})"

        :string ->
          "{b, addrs} = Wire.create_strings(b, list, [])\nWire.offset_vector(b, addrs)"

        {:table, fqn} ->
          "list = #{sort_by_key_step(fqn, schema, ns)}\n" <>
            "{b, addrs} = #{fqn_to_module(fqn, ns)}.build_vec(b, list, [])\n" <>
            "Wire.offset_vector(b, addrs)"

        {:enum, fqn} ->
          %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
          sz = Schema.scalar_size(u)
          kind = if u == :bool, do: :u8, else: u

          "Wire.create_vector(b, Wire.pack_#{kind}(Enum.map(list, &#{fqn_to_module(fqn, ns)}.value/1), #{name}, <<>>), length(list), #{sz}, #{max(sz, force)})"

        {:struct, fqn} ->
          %SchemaStruct{size: sz, align: al} = Schema.get(schema, fqn)

          "Wire.create_vector(b, #{fqn_to_module(fqn, ns)}.encode_vec(list), length(list), #{sz}, #{max(al, force)})"
      end

    """
        {b, #{var}} =
          case #{field_lookup} do
            nil ->
              {b, nil}

            list when is_list(list) ->
              #{write}
          end
    """
  end

  defp force_align(%{attributes: attrs}) do
    case Map.get(attrs, :force_align, 1) do
      n when is_integer(n) and n >= 1 -> n
      _ -> 1
    end
  end

  defp force_align(_), do: 1

  defp build_vector_prelude(f, var, field_lookup, inner, schema, ns) do
    # `(force_align: N)` on the vector field raises the element
    # alignment to at least N, so the contiguous vector body starts
    # at an N-aligned offset.
    force = force_align(f)

    case inner do
      {:scalar, kind} ->
        sz = Schema.scalar_size(kind)
        elem_align = max(sz, force)

        """
            {b, #{var}} =
              case #{field_lookup} do
                nil ->
                  {b, nil}

                list when is_list(list) ->
                  list = Enum.map(list, &Wire.check_scalar!(&1, #{inspect(kind)}, #{inspect(f.name)}))
                  Wire.create_scalar_vector(b, list, #{sz}, #{elem_align}, &Wire.push_#{kind}/2)
              end
        """

      :string ->
        # Vectors of strings store uoffsets (4-byte elements). force
        # alignment bumps the body-start alignment but the
        # `create_offset_vector` helper hard-codes elem alignment to 4;
        # for force_align > 4 we'd need a richer offset-vector helper.
        # Common case is force_align <= 4, which is a no-op here.
        _ = force

        """
            {b, #{var}} =
              case #{field_lookup} do
                nil ->
                  {b, nil}

                list when is_list(list) ->
                  {addrs, b} =
                    Enum.map_reduce(list, b, fn s, acc ->
                      {acc2, a} = Wire.create_string(acc, s)
                      {a, acc2}
                    end)

                  Wire.create_offset_vector(b, addrs)
              end
        """

      {:table, fqn} ->
        # If the inner table has a `(key)` field, sort the list by
        # that field's value before writing — so the wire order is
        # ascending by key and `find_<field>_by_<key>/3` (which does
        # a binary search) actually finds matches.
        sort_step = sort_by_key_step(fqn, schema, ns)

        """
            {b, #{var}} =
              case #{field_lookup} do
                nil ->
                  {b, nil}

                list when is_list(list) ->
                  list = #{sort_step}

                  {addrs, b} =
                    Enum.map_reduce(list, b, fn item, acc ->
                      {acc2, a} = #{fqn_to_module(fqn, ns)}.build(acc, item)
                      {a, acc2}
                    end)

                  Wire.create_offset_vector(b, addrs)
              end
        """

      {:enum, fqn} ->
        %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
        sz = Schema.scalar_size(u)
        elem_align = max(sz, force)
        mod = fqn_to_module(fqn, ns)
        check_kind = if u == :bool, do: :u8, else: u

        """
            {b, #{var}} =
              case #{field_lookup} do
                nil ->
                  {b, nil}

                list when is_list(list) ->
                  ints =
                    Enum.map(list, &Wire.check_scalar!(#{mod}.value(&1), #{inspect(check_kind)}, #{inspect(f.name)}))

                  Wire.create_scalar_vector(b, ints, #{sz}, #{elem_align}, &Wire.push_#{u}/2)
              end
        """

      {:struct, fqn} ->
        %SchemaStruct{size: sz, align: al} = Schema.get(schema, fqn)
        # `force_align` positions the vector body as a whole
        # (`start_vector`); the elements inside it are packed at the
        # struct's own alignment. Aligning each element to the forced
        # value would pad between elements whenever the struct size is
        # not a multiple of it.
        elem_align = max(al, force)
        mod = fqn_to_module(fqn, ns)

        """
            {b, #{var}} =
              case #{field_lookup} do
                nil ->
                  {b, nil}

                list when is_list(list) ->
                  count = length(list)
                  b1 = Wire.start_vector(b, count, #{sz}, #{elem_align})

                  b2 =
                    list
                    |> Enum.reverse()
                    |> Enum.reduce(b1, fn item, acc ->
                      acc = Wire.align(acc, #{al})
                      bin = #{mod}.encode(item)
                      %{acc | bytes: [bin | acc.bytes], size: acc.size + byte_size(bin)}
                    end)

                  Wire.end_vector(b2, count)
              end
        """

      {:union, _fqn} ->
        # Handled in build_subobject_for_field directly so it can
        # expose both `addr_<name>_types` and `addr_<name>` to
        # build_field_add. Should not reach here.
        raise "vector-of-union handled in build_subobject_for_field"
    end
  end

  defp build_field_adds(t, schema, addrs, ns, compact?) do
    t.fields
    |> Enum.reverse()
    |> Enum.map_join("", fn f ->
      if compact?,
        do: compact_field_add(f, schema, addrs, ns),
        else: build_field_add(f, schema, addrs, ns)
    end)
  end

  # Compact flavor of the inline (scalar / enum / union discriminator)
  # field writes: per-kind helpers instead of a validator dispatching
  # on a kind atom plus a captured push function. Offset and struct
  # fields are written as in the regular output.
  defp compact_field_add(f, schema, addrs, ns) do
    slot = f.vtable_slot
    name = inspect(f.name)

    case f.type do
      {:scalar, kind} ->
        default = default_value(f, schema)

        hashed = fn raw ->
          case Map.get(f.attributes, :hash) do
            nil -> raw
            alg when is_binary(alg) -> "Wire.maybe_#{alg}(#{raw})"
          end
        end

        if f.default == :null do
          # Optional (`= null`): nil omits the slot, anything else is
          # written even when it equals the type's zero value.
          """
              b =
                case #{hashed.("Map.get(value, #{name})")} do
                  nil -> b
                  v -> Wire.put_#{kind}(b, #{slot}, Wire.check_#{kind}(v, #{name}))
                end
          """
        else
          value = hashed.("Map.get(value, #{name}, #{inspect(default)})")

          """
              b = Wire.add_#{kind}(b, #{slot}, Wire.check_#{kind}(#{value}, #{name}), #{inspect(default)})
          """
        end

      {:enum, fqn} ->
        %SchemaEnum{underlying_type: u} = enum_rec = Schema.get(schema, fqn)
        optional? = f.default == :null
        default = default_value(f, schema)
        mod = fqn_to_module(fqn, ns)
        # `value/1` only returns values the schema declares, all of
        # which the resolver has range-checked — no runtime check.
        kind = if u == :bool, do: :u8, else: u

        nil_branch =
          if optional? or default == nil,
            do: "b",
            else: "throw({:invalid_scalar, #{name}, #{inspect(kind)}, nil})"

        {lookup, write} =
          if optional? do
            {"Map.get(value, #{name})", "Wire.put_#{kind}(b, #{slot}, #{mod}.value(v))"}
          else
            {"Map.get(value, #{name}, #{inspect(default)})",
             "Wire.add_#{kind}(b, #{slot}, #{mod}.value(v), #{enum_default_int(enum_rec, default)})"}
          end

        """
            b =
              case #{lookup} do
                nil -> #{nil_branch}
                v -> #{write}
              end
        """

      {:union, fqn} ->
        {u, _sz} = union_disc_info(fqn, schema)

        """
            b = Wire.add_field_offset(b, #{slot}, addr_#{f.name})
            b = Wire.add_#{u}(b, #{slot - 2}, disc_#{f.name}, 0)
        """

      _ ->
        build_field_add(f, schema, addrs, ns)
    end
  end

  defp build_field_add(f, schema, addrs, ns) do
    slot = f.vtable_slot

    case f.type do
      {:scalar, kind} ->
        # `= null` marks the field optional: nil is the omission
        # sentinel (so the slot is skipped when absent), and the
        # validator lets nil pass through.
        optional? = f.default == :null
        default = default_value(f, schema)

        raw_value =
          "Map.get(value, #{inspect(f.name)}, #{inspect(default)})"

        # `(hash: "fnv1_32")` etc. lets the user pass a string in place
        # of the int; the encoder hashes it on the way down. Integers
        # pass through unchanged. Validation runs post-hash, on the
        # integer headed for the wire.
        value_expr =
          case Map.get(f.attributes, :hash) do
            nil ->
              raw_value

            alg when is_binary(alg) ->
              "Wire.maybe_hash(#{raw_value}, #{inspect(String.to_atom(alg))})"
          end

        check_fn =
          if optional?, do: "Wire.check_optional_scalar!", else: "Wire.check_scalar!"

        checked = "#{check_fn}(#{value_expr}, #{inspect(kind)}, #{inspect(f.name)})"

        push_fn =
          if kind == :bool, do: "&Wire.push_bool/2", else: "&Wire.push_#{kind}/2"

        default_for_push = if optional?, do: nil, else: default

        """
            b = Wire.add_field_scalar(b, #{slot}, #{checked}, #{inspect(default_for_push)}, #{push_fn})
        """

      :string ->
        var = Map.get(addrs, f.name)

        """
            b = Wire.add_field_offset(b, #{slot}, #{var})
        """

      {:vector, {:union, _}} ->
        # Two parallel vtable slots: type vector at slot - 2, value
        # vector at slot.
        {:union_vec, types_var, values_var} = Map.get(addrs, f.name)
        disc_slot = slot - 2

        """
            b = Wire.add_field_offset(b, #{slot}, #{values_var})
            b = Wire.add_field_offset(b, #{disc_slot}, #{types_var})
        """

      {:vector, _} ->
        var = Map.get(addrs, f.name)

        """
            b = Wire.add_field_offset(b, #{slot}, #{var})
        """

      {:table, _fqn} ->
        var = Map.get(addrs, f.name)

        """
            b = Wire.add_field_offset(b, #{slot}, #{var})
        """

      {:enum, fqn} ->
        %SchemaEnum{underlying_type: u} = enum_rec = Schema.get(schema, fqn)
        optional? = f.default == :null
        default = default_value(f, schema)
        mod = fqn_to_module(fqn, ns)

        push_fn =
          if u == :bool, do: "&Wire.push_u8/2", else: "&Wire.push_#{u}/2"

        check_kind = if u == :bool, do: :u8, else: u

        checked =
          "Wire.check_scalar!(#{mod}.value(v), #{inspect(check_kind)}, #{inspect(f.name)})"

        # A nil value means: omit when the field is optional (`= null`)
        # or has no representable default (empty enum); otherwise it's
        # a wrong-typed value and gets the same tagged throw the
        # scalar validator uses.
        nil_branch =
          if optional? or default == nil do
            "b"
          else
            "throw({:invalid_scalar, #{inspect(f.name)}, #{inspect(check_kind)}, nil})"
          end

        {lookup, default_for_push} =
          if optional? do
            {"Map.get(value, #{inspect(f.name)})", nil}
          else
            {"Map.get(value, #{inspect(f.name)}, #{inspect(default)})",
             enum_default_int(enum_rec, default)}
          end

        """
            b =
              case #{lookup} do
                nil -> #{nil_branch}
                v -> Wire.add_field_scalar(b, #{slot}, #{checked}, #{inspect(default_for_push)}, #{push_fn})
              end
        """

      {:struct, fqn} ->
        %SchemaStruct{align: al} = Schema.get(schema, fqn)
        mod = fqn_to_module(fqn, ns)

        """
            b =
              case Map.get(value, #{inspect(f.name)}) do
                nil -> b
                v -> Wire.add_field_struct(b, #{slot}, #{mod}.encode(v), #{al})
              end
        """

      {:union, fqn} ->
        # `slot` is the value slot; discriminator lives at slot - 2 and
        # is written at the union's underlying width.
        disc_slot = slot - 2
        disc_var = "disc_#{f.name}"
        addr_var = "addr_#{f.name}"
        {u, _sz} = union_disc_info(fqn, schema)

        """
            b = Wire.add_field_offset(b, #{slot}, #{addr_var})
            b = Wire.add_field_scalar(b, #{disc_slot}, #{disc_var}, 0, &Wire.push_#{u}/2)
        """
    end
  end

  # The wire type and byte width of a union's discriminator — `:u8`/1
  # historically, wider when the schema declares an underlying type
  # (`union U : int { … }`).
  defp union_disc_info(fqn, schema) do
    %SchemaUnion{underlying_type: u} = Schema.get(schema, fqn)
    {u, Schema.scalar_size(u)}
  end

  # -----------------------------------------------------------------------
  # Verifier
  # -----------------------------------------------------------------------

  # JSON keys that the to_json_map must emit *even when nil*, matching
  # flatc's behavior:
  #
  # * Optional scalar fields (`field: int = null`) — flatc emits
  #   `"field": null` when the slot is absent from the vtable; our
  #   decoder returns nil for those, and the reject filter would
  #   otherwise drop the key entirely.
  defp always_emit_keys(t) do
    keys =
      t.fields
      |> reject_deprecated()
      |> Enum.filter(fn f -> f.default == :null end)
      |> Enum.map(fn f -> Atom.to_string(f.name) end)

    inspect(keys)
  end

  # True if any of the table's fields needs to recurse with `depth - 1`.
  # When false, the verifier's `depth` parameter is unused and the
  # generated source uses `_depth` to keep the compiler quiet.
  defp recurses?(t) do
    Enum.any?(t.fields, fn f -> recurses_field?(f.type) end)
  end

  defp recurses_field?({:table, _}), do: true
  defp recurses_field?({:union, _}), do: true
  defp recurses_field?({:vector, {:table, _}}), do: true
  defp recurses_field?({:vector, {:union, _}}), do: true
  defp recurses_field?(_), do: false

  defp build_verify_at(t, schema, ns, compact?) do
    # Deprecated fields keep their per-field content clause: our
    # decoder still reads them when present, so the verifier must
    # cover everything decode dereferences. Only the *required*
    # enforcement is dropped (below) — our own encoder never writes
    # deprecated slots, so a required-and-deprecated field would
    # otherwise reject every buffer we produce. flatc's generated
    # verifier likewise skips the check for deprecated fields.
    field_clauses =
      t.fields
      |> Enum.map(fn f -> verify_field(f, schema, ns, compact?) end)
      |> Enum.reject(&(&1 == ""))

    required_clauses =
      t.fields
      |> reject_deprecated()
      |> Enum.filter(fn f -> Map.get(f.attributes, :required) == true end)
      |> Enum.map(&verify_required_field/1)

    clauses = required_clauses ++ field_clauses

    case clauses do
      [] ->
        "      :ok\n"

      _ ->
        joined = Enum.map_join(clauses, ",\n         ", &String.trim/1)

        """
              with #{joined} do
                :ok
              end
        """
    end
  end

  defp verify_required_field(f) do
    """
    :ok <- (if Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) == 0,
              do: {:error, {:missing_required, #{inspect(f.name)}}, [#{inspect(f.name)}]},
              else: :ok)
    """
  end

  # Every present slot's voffset comes straight out of the (untrusted)
  # vtable, so each clause first checks the slot's bytes fit inside the
  # table's inline area via `Wire.verify_inline_field/3` — scalars and
  # inline structs in full, offset-typed fields for their 4-byte
  # uoffset — before anything dereferences it.
  defp verify_field(f, schema, ns, compact?) do
    # Fields whose check can only fail in one of the Wire primitives
    # (a 2-tuple error, never a nested path). The compact flavor wraps
    # those with `verify_leaf/2`, so that in a module where every
    # helper is private neither wrapper carries a clause that nothing
    # can reach.
    leaf = if compact?, do: "Wire.verify_leaf", else: "Wire.verify_path"

    case f.type do
      {:scalar, kind} ->
        verify_inline_only_field(f, Schema.scalar_size(kind), leaf)

      {:enum, fqn} ->
        %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
        verify_inline_only_field(f, Schema.scalar_size(u), leaf)

      {:struct, fqn} ->
        %SchemaStruct{size: sz} = Schema.get(schema, fqn)
        verify_inline_only_field(f, sz, leaf)

      :string ->
        """
        :ok <- #{leaf}(
                 (case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                    0 -> :ok
                    o ->
                      with :ok <- Wire.verify_inline_field(inline_size, o, 4),
                           {:ok, abs_pos} <- Wire.verify_follow_uoffset(buf, pos + o) do
                        Wire.verify_string_at(buf, abs_pos)
                      end
                  end),
                 #{inspect(f.name)})
        """

      {:vector, {:union, fqn}} ->
        verify_union_vector_field(f, fqn, schema, ns)

      {:vector, inner} ->
        verify_vector_field(f, inner, schema, ns, leaf)

      {:table, fqn} ->
        mod = fqn_to_module(fqn, ns)

        """
        :ok <- Wire.verify_path(
                 (case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                    0 -> :ok
                    o ->
                      with :ok <- Wire.verify_inline_field(inline_size, o, 4),
                           {:ok, abs_pos} <- Wire.verify_follow_uoffset(buf, pos + o) do
                        #{mod}.__verify_at__(buf, abs_pos, depth - 1, budget)
                      end
                  end),
                 #{inspect(f.name)})
        """

      {:union, fqn} ->
        mod = fqn_to_module(fqn, ns)
        disc_slot = f.vtable_slot - 2
        {u, sz} = union_disc_info(fqn, schema)

        """
        :ok <- Wire.verify_path(
                 (case Wire.read_vtable_field(buf, pos, #{disc_slot}) do
                    0 -> :ok
                    type_o ->
                      with :ok <- Wire.verify_inline_field(inline_size, type_o, #{sz}) do
                        case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                          0 -> :ok
                          value_o ->
                            with :ok <- Wire.verify_inline_field(inline_size, value_o, 4),
                                 {:ok, abs_pos} <- Wire.verify_follow_uoffset(buf, pos + value_o) do
                              disc = Wire.read_#{u}(buf, pos + type_o)
                              #{mod}.__verify_variant__(buf, disc, abs_pos, depth - 1, budget)
                            end
                        end
                      end
                  end),
                 #{inspect(f.name)})
        """
    end
  end

  defp verify_inline_only_field(f, field_bytes, leaf) do
    """
    :ok <- #{leaf}(
             (case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                0 -> :ok
                o -> Wire.verify_inline_field(inline_size, o, #{field_bytes})
              end),
             #{inspect(f.name)})
    """
  end

  # Vector-of-union: two parallel vectors that must agree. Mirrors
  # flatc's generated Verify<Union>Vector: both-or-neither present,
  # equal element counts, and NONE (discriminator 0) elements verified
  # by skipping their value slot entirely.
  defp verify_union_vector_field(f, fqn, schema, ns) do
    mod = fqn_to_module(fqn, ns)
    disc_slot = f.vtable_slot - 2
    {u, sz} = union_disc_info(fqn, schema)

    """
    :ok <- Wire.verify_path(
             (case {Wire.read_vtable_field(buf, pos, #{disc_slot}),
                    Wire.read_vtable_field(buf, pos, #{f.vtable_slot})} do
                {0, 0} ->
                  :ok

                {type_o, value_o} when type_o == 0 or value_o == 0 ->
                  {:error, :union_vector_presence_mismatch}

                {type_o, value_o} ->
                  with :ok <- Wire.verify_inline_field(inline_size, type_o, 4),
                       :ok <- Wire.verify_inline_field(inline_size, value_o, 4),
                       {:ok, types_pos} <- Wire.verify_follow_uoffset(buf, pos + type_o),
                       {:ok, vals_pos} <- Wire.verify_follow_uoffset(buf, pos + value_o),
                       {:ok, types_count} <- Wire.verify_vector_at(buf, types_pos, #{sz}),
                       {:ok, values_count} <- Wire.verify_vector_at(buf, vals_pos, 4),
                       :ok <-
                         (if types_count == values_count,
                            do: :ok,
                            else: {:error, {:union_vector_count_mismatch, types_count, values_count}}),
                       :ok <- Wire.verify_charge(budget, types_count * #{sz + 4}) do
                    Enum.reduce_while(0..(types_count - 1)//1, :ok, fn i, _ ->
                      case Wire.read_#{u}(buf, Wire.vector_elem_pos(types_pos, i, #{sz})) do
                        0 ->
                          {:cont, :ok}

                        disc ->
                          with {:ok, abs_pos} <-
                                 Wire.verify_follow_uoffset(buf, Wire.vector_elem_pos(vals_pos, i, 4)),
                               :ok <- #{mod}.__verify_variant__(buf, disc, abs_pos, depth - 1, budget) do
                            {:cont, :ok}
                          else
                            err -> {:halt, Wire.verify_path(err, i)}
                          end
                      end
                    end)
                  end
              end),
             #{inspect(f.name)})
    """
  end

  defp verify_vector_field(f, inner, schema, ns, leaf) do
    case vector_elem_verify(inner, schema, ns) do
      # Fixed-size inline elements (scalars, enums, structs):
      # `Wire.verify_vector_at/3` has already bounds-checked the whole
      # `count * elem_size` span, so there is nothing left to check per
      # element.
      {elem_size, :inline} ->
        """
        :ok <- #{leaf}(
                 (case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                    0 -> :ok
                    o ->
                      with :ok <- Wire.verify_inline_field(inline_size, o, 4),
                           {:ok, vec_pos} <- Wire.verify_follow_uoffset(buf, pos + o),
                           {:ok, _count} <- Wire.verify_vector_at(buf, vec_pos, #{elem_size}) do
                        :ok
                      end
                  end),
                 #{inspect(f.name)})
        """

      {elem_size, elem_verifier} ->
        """
        :ok <- Wire.verify_path(
                 (case Wire.read_vtable_field(buf, pos, #{f.vtable_slot}) do
                    0 -> :ok
                    o ->
                      with :ok <- Wire.verify_inline_field(inline_size, o, 4),
                           {:ok, vec_pos} <- Wire.verify_follow_uoffset(buf, pos + o),
                           {:ok, count} <- Wire.verify_vector_at(buf, vec_pos, #{elem_size}),
                           :ok <- Wire.verify_charge(budget, count * #{elem_size}) do
                        Enum.reduce_while(0..(count - 1)//1, :ok, fn i, _acc ->
                          elem_pos = Wire.vector_elem_pos(vec_pos, i, #{elem_size})
                          case #{elem_verifier} do
                            :ok -> {:cont, :ok}
                            err -> {:halt, Wire.verify_path(err, i)}
                          end
                        end)
                      end
                  end),
                 #{inspect(f.name)})
        """
    end
  end

  # Returns {elem_size, verify_expr} where verify_expr uses `elem_pos`,
  # `buf`, and `depth` and produces :ok or {:error, _}.
  defp vector_elem_verify({:scalar, kind}, _, _ns), do: {Schema.scalar_size(kind), :inline}

  defp vector_elem_verify(:string, _, _ns),
    do:
      {4,
       "(case Wire.verify_follow_uoffset(buf, elem_pos) do {:ok, sp} -> Wire.verify_string_at(buf, sp); e -> e end)"}

  defp vector_elem_verify({:enum, fqn}, schema, _ns) do
    %SchemaEnum{underlying_type: u} = Schema.get(schema, fqn)
    {Schema.scalar_size(u), :inline}
  end

  defp vector_elem_verify({:struct, fqn}, schema, _ns) do
    %SchemaStruct{size: sz} = Schema.get(schema, fqn)
    {sz, :inline}
  end

  defp vector_elem_verify({:table, fqn}, _, ns),
    do:
      {4,
       "(case Wire.verify_follow_uoffset(buf, elem_pos) do {:ok, tp} -> #{fqn_to_module(fqn, ns)}.__verify_at__(buf, tp, depth - 1, budget); e -> e end)"}

  # Vectors of unions never reach here: `verify_field/3` routes them to
  # `verify_union_vector_field/4` (two parallel vtable slots).

  # -----------------------------------------------------------------------
  # JSON map builders
  # -----------------------------------------------------------------------

  defp build_to_json_map(t, schema, ns) do
    t.fields
    # `(deprecated)` fields are intentionally dropped from JSON
    # output: to_json reflects what encode/1 would write, and flatc's
    # *generated* readers can't see deprecated fields at all. Note
    # that flatc's schema-driven `flatc --json` tool diverges here —
    # probed at 25.12.19, it prints a deprecated field whenever the
    # buffer physically contains the slot (and its JSON parser will
    # happily accept and write one, too).
    |> reject_deprecated()
    |> Enum.map_join("", fn f ->
      key = inspect(Atom.to_string(f.name))
      val = "Map.get(value, #{inspect(f.name)})"

      case f.type do
        {:union, fqn} ->
          mod = fqn_to_module(fqn, ns)
          type_key = inspect(Atom.to_string(f.name) <> "_type")

          """
                {#{type_key}, #{mod}.__to_json_type__(#{val})},
                {#{key}, #{mod}.__to_json_value__(#{val})},
          """

        {:vector, {:union, fqn}} ->
          mod = fqn_to_module(fqn, ns)
          type_key = inspect(Atom.to_string(f.name) <> "_type")

          """
                {#{type_key}, Enum.map(#{val} || [], &#{mod}.__to_json_type__/1)},
                {#{key}, Enum.map(#{val} || [], &#{mod}.__to_json_value__/1)},
          """

        _ ->
          # Always emit scalars, enums, and structs (the value we
          # decoded — even when it's the schema default — matches
          # flatc's output when run with `--defaults-json`). Nil and
          # empty-list values get filtered out at the end of
          # `__to_json_map__`, which mirrors flatc omitting fields
          # genuinely absent from the vtable.
          expr = to_json_value_expr(f.type, val, schema, ns)
          "      {#{key}, #{expr}},\n"
      end
    end)
  end

  defp build_from_json_map(t, schema, ns, compact?) do
    Enum.map_join(t.fields, "", fn f ->
      key = inspect(Atom.to_string(f.name))

      case f.type do
        {:union, fqn} ->
          mod = fqn_to_module(fqn, ns)
          type_key = inspect(Atom.to_string(f.name) <> "_type")

          "      #{f.name}: #{mod}.__from_json__(Map.get(map, #{type_key}), Map.get(map, #{key})),\n"

        {:vector, {:union, fqn}} ->
          mod = fqn_to_module(fqn, ns)
          type_key = inspect(Atom.to_string(f.name) <> "_type")

          """
                #{f.name}:
                  Enum.zip(
                    Map.get(map, #{type_key}) || [],
                    Map.get(map, #{key}) || []
                  )
                  |> Enum.map(fn {t, v} -> #{mod}.__from_json__(t, v) end),
          """

        _ ->
          # `v` is known non-nil inside the `v ->` clause below, so the
          # top-level conversion skips the nil guard the vector-element
          # form needs (the type checker flags the dead comparison).
          expr = from_json_present_expr(f.type, "v", schema, ns)
          # `(hash: "fnv1_32")` accepts a JSON string at the input side
          # and hashes it. JSON values that are already integers pass
          # through `Wire.maybe_hash/2` unchanged.
          expr =
            case Map.get(f.attributes, :hash) do
              nil ->
                expr

              alg when is_binary(alg) and compact? ->
                "Wire.maybe_#{alg}(#{expr})"

              alg when is_binary(alg) ->
                "Wire.maybe_hash(#{expr}, #{inspect(String.to_atom(alg))})"
            end

          # flatc omits default-valued fields from its JSON output, so
          # a missing (or explicitly-null) key means "schema default",
          # not nil — otherwise from_json |> encode would fail scalar
          # validation on every omitted field.
          default = inspect(default_value(f, schema))

          "      #{f.name}: (case Map.get(map, #{key}) do nil -> #{default}; v -> #{expr} end),\n"
      end
    end)
  end

  defp to_json_value_expr({:scalar, k}, val, _, _ns) when k in [:f32, :f64] do
    "(case #{val} do :nan -> \"nan\"; :infinity -> \"inf\"; :neg_infinity -> \"-inf\"; v -> v end)"
  end

  defp to_json_value_expr({:scalar, _}, val, _, _ns), do: val
  defp to_json_value_expr(:string, val, _, _ns), do: val

  defp to_json_value_expr({:enum, fqn}, val, _, ns),
    do: "if(#{val} == nil, do: nil, else: #{fqn_to_module(fqn, ns)}.__to_json__(#{val}))"

  defp to_json_value_expr({:struct, fqn}, val, _, ns),
    do: "if(#{val} == nil, do: nil, else: #{fqn_to_module(fqn, ns)}.__to_json_map__(#{val}))"

  defp to_json_value_expr({:table, fqn}, val, _, ns),
    do: "if(#{val} == nil, do: nil, else: #{fqn_to_module(fqn, ns)}.__to_json_map__(#{val}))"

  defp to_json_value_expr({:vector, inner}, val, schema, ns) do
    inner_expr = to_json_value_expr(inner, "v", schema, ns)
    "Enum.map(#{val} || [], fn v -> #{inner_expr} end)"
  end

  # Unreachable: union fields (and vectors of unions) are handled by
  # the dedicated branches in `build_to_json_map`; kept for totality.
  defp to_json_value_expr({:union, _}, _val, _schema, _ns), do: "nil"

  defp from_json_present_expr({:enum, fqn}, val, _, ns),
    do: "#{fqn_to_module(fqn, ns)}.__from_json__(#{val})"

  defp from_json_present_expr({kind, fqn}, val, _, ns) when kind in [:struct, :table],
    do: "#{fqn_to_module(fqn, ns)}.__from_json_map__(#{val})"

  defp from_json_present_expr(type, val, schema, ns),
    do: from_json_value_expr(type, val, schema, ns)

  defp from_json_value_expr({:scalar, k}, val, _, _ns) when k in [:f32, :f64] do
    "(case #{val} do \"nan\" -> :nan; \"inf\" -> :infinity; \"-inf\" -> :neg_infinity; v -> v end)"
  end

  defp from_json_value_expr({:scalar, _}, val, _, _ns), do: val
  defp from_json_value_expr(:string, val, _, _ns), do: val

  defp from_json_value_expr({:enum, fqn}, val, _, ns),
    do: "if(#{val} == nil, do: nil, else: #{fqn_to_module(fqn, ns)}.__from_json__(#{val}))"

  defp from_json_value_expr({:struct, fqn}, val, _, ns),
    do: "if(#{val} == nil, do: nil, else: #{fqn_to_module(fqn, ns)}.__from_json_map__(#{val}))"

  defp from_json_value_expr({:table, fqn}, val, _, ns),
    do: "if(#{val} == nil, do: nil, else: #{fqn_to_module(fqn, ns)}.__from_json_map__(#{val}))"

  defp from_json_value_expr({:vector, inner}, val, schema, ns) do
    inner_expr = from_json_value_expr(inner, "v", schema, ns)
    "Enum.map(#{val} || [], fn v -> #{inner_expr} end)"
  end

  # Unreachable: union fields (and vectors of unions) are handled by
  # the dedicated branches in `build_from_json_map`; kept for totality.
  defp from_json_value_expr({:union, _}, _val, _schema, _ns), do: "nil"

  # -----------------------------------------------------------------------
  # Misc
  # -----------------------------------------------------------------------

  defp trim_trailing_comma(s) do
    String.replace(s, ~r/,\n$/, "\n")
  end

  defp fqn_to_module(fqn, ns), do: Naming.module_name(fqn, ns)
end
