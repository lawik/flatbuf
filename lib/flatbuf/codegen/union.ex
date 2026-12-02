defmodule Flatbuf.Codegen.Union do
  @moduledoc """
  Emits an Elixir module for a FlatBuffers `union` declaration.

  The module owns the discriminator ↔ variant mapping and the two
  per-direction dispatch helpers:

  * `decode_variant/3` — given a discriminator integer and the
    referenced position in the buffer, return `{variant_atom, value}`.
  * `build_variant/3` — given a variant atom and a value, write it into
    the buffer and return `{builder, addr}` so the calling table can
    add `(discriminator, uoffset)` as a pair of fields.

  Variant 0 is always the implicit `:NONE`.
  """

  alias Flatbuf.Codegen.Naming
  alias Flatbuf.Schema
  alias Flatbuf.Schema.Struct, as: SchemaStruct
  alias Flatbuf.Schema.Union

  @spec generate(Union.t(), Schema.t(), keyword()) :: {module(), String.t()}
  def generate(%Union{} = u, %Schema{} = schema, opts) do
    wire_module = Keyword.fetch!(opts, :wire_module)
    # The `:namespace` override is threaded explicitly (trailing `ns`
    # arg) through every helper that maps FQNs to module names.
    ns = Keyword.get(opts, :namespace)
    module_name = fqn_to_module(u.name, ns)
    module_atom = Module.concat([module_name])

    json? = Keyword.get(opts, :json, true)
    verify? = Keyword.get(opts, :verify, true)
    accessors? = Keyword.get(opts, :accessors, true)

    # Tables left out of the output (single-module `:exclude`). Their
    # variants keep their discriminators, but reading or writing one
    # is an `{:excluded_union_member, variant}` error instead of a
    # reference to code that does not exist.
    excluded = Keyword.get(opts, :exclude, [])
    # Compact flavor (single-module output): the decode budget is an
    # integer threaded through the decoders, so `decode_variant/5`
    # returns `{value, budget}`.
    compact? = Keyword.get(opts, :compact, false)

    type_spec = build_type_spec(u, schema, ns, excluded)
    disc_clauses = build_disc_clauses(u, excluded)
    atom_clauses = build_atom_clauses(u)

    decode_funs =
      if compact?,
        do: build_compact_decode(u, ns, excluded),
        else: build_decode_funs(u, schema, ns, excluded)

    build_clauses = build_build_clauses(u, schema, ns, excluded)
    json_funs = if json?, do: build_json_funs(u, ns, excluded), else: ""
    verify_funs = if verify?, do: build_verify_funs(u, schema, ns, excluded), else: ""

    # The Wire alias is needed by string variants (decode + build),
    # struct variants (build), the public `decode_variant/3` wrapper,
    # and every `__verify_variant__/5` clause (error-path threading).
    # A union of only table variants generated without those would
    # otherwise carry an unused alias.
    needs_wire? =
      u.variants != [] and
        (accessors? or verify? or
           Enum.any?(u.variants, fn {_name, type, _disc} -> not match?({:table, _}, type) end))

    wire_alias = if needs_wire?, do: "  alias #{inspect(wire_module)}, as: Wire\n", else: ""

    # A signed underlying type (`union U : int { … }`) admits negative
    # discriminator values, so the spec widens from the historical
    # non_neg_integer().
    disc_t =
      if u.underlying_type in [:i8, :i16, :i32, :i64],
        do: "integer()",
        else: "non_neg_integer()"

    # `Wire.with_limits/3` lives in the Wire module, so the convenience
    # wrapper is only emitted when the union aliases it.
    decode_wrapper =
      if accessors? and needs_wire? do
        """

          @doc \"\"\"
          Decode a union value at `abs_pos`, given its discriminator. The
          `abs_pos` is the absolute target of the uoffset_t the table field
          stored — i.e. for a table variant, the table position; for a
          string variant, the start of the u32 length; for a struct variant,
          the start of the inline struct bytes.

          Applies the default decode limits (see the table `decode/2`) and
          raises `ArgumentError` when one is exceeded.
          \"\"\"
          def decode_variant(buf, disc, abs_pos) do
            Wire.with_limits(buf, [], &decode_variant(buf, disc, abs_pos, &1, &2))
          end
        """
      else
        ""
      end

    source = """
    defmodule #{module_name} do
      #{Flatbuf.Codegen.moduledoc(opts, "Generated from FlatBuffers union #{u.name}. Do not edit.")}

    #{wire_alias}
      @type t :: #{type_spec}

      @doc "Integer discriminator for a variant atom (0 for :NONE)."
      @spec discriminator(atom()) :: #{disc_t}
      def discriminator(:NONE), do: 0
    #{disc_clauses}
      @doc "Variant atom for an integer discriminator."
      @spec variant_atom(#{disc_t}) :: atom() | nil
      def variant_atom(0), do: :NONE
    #{atom_clauses}  def variant_atom(_), do: nil
    #{decode_wrapper}
    #{decode_funs}
      @doc \"\"\"
      Build a variant value into the builder. Returns `{builder, addr}`.
      For `:NONE`, returns `{builder, nil}`.
      \"\"\"
      def build_variant(b, :NONE, _value), do: {b, nil}
    #{build_clauses}#{json_funs}#{verify_funs}end
    """

    {module_atom, source}
  end

  defp build_decode_funs(u, schema, ns, excluded) do
    """
      @doc false
      def decode_variant(_buf, 0, _abs_pos, _depth, _budget), do: nil
    #{build_decode_clauses(u, schema, ns, excluded)}  def decode_variant(_buf, disc, _abs_pos, _depth, _budget), do: {:unknown_variant, disc}
    """
  end

  defp build_compact_decode(u, ns, excluded) do
    clauses =
      u.variants
      |> dedup_by_disc()
      |> Enum.map_join("", fn {name, type, disc} ->
        case type do
          {:table, fqn} ->
            if fqn in excluded do
              # Travels the same way a decode limit does: thrown, and
              # returned by the generated `decode` as `{:error, _}`.
              "  def decode_variant(_buf, #{disc}, _abs_pos, _depth, _budget), " <>
                "do: throw({:flatbuf_limit, {:excluded_union_member, #{inspect(name)}}})\n"
            else
              """
                def decode_variant(buf, #{disc}, abs_pos, depth, budget) do
                  {value, budget} = #{fqn_to_module(fqn, ns)}.decode_at(buf, abs_pos, depth, budget)
                  {{#{inspect(name)}, value}, budget}
                end
              """
            end

          {:struct, fqn} ->
            "  def decode_variant(buf, #{disc}, abs_pos, _depth, budget), " <>
              "do: {{#{inspect(name)}, #{fqn_to_module(fqn, ns)}.decode_at(buf, abs_pos)}, budget}\n"

          :string ->
            "  def decode_variant(buf, #{disc}, abs_pos, _depth, budget), " <>
              "do: {{#{inspect(name)}, Wire.read_string_at(buf, abs_pos)}, budget}\n"
        end
      end)

    size = Schema.scalar_size(u.underlying_type)

    """
      @doc false
      def decode_variant(_buf, 0, _abs_pos, _depth, budget), do: {nil, budget}
    #{clauses}  def decode_variant(_buf, disc, _abs_pos, _depth, budget), do: {{:unknown_variant, disc}, budget}

      @doc false
      # Decode `count` union values from the parallel type / value
      # vectors whose elements start at `types_pos` / `values_pos`. A
      # NONE (0) element is nil and its value slot is never followed.
      def decode_vec(_buf, _types_pos, _values_pos, 0, _depth, budget, acc),
        do: {:lists.reverse(acc), budget}

      def decode_vec(buf, types_pos, values_pos, count, depth, budget, acc) do
        {value, budget} =
          case Wire.read_#{u.underlying_type}(buf, types_pos) do
            0 -> {nil, budget}
            disc -> decode_variant(buf, disc, Wire.follow_uoffset(buf, values_pos), depth, budget)
          end

        decode_vec(buf, types_pos + #{size}, values_pos + 4, count - 1, depth, budget, [value | acc])
      end
    """
  end

  defp build_json_funs(u, ns, excluded) do
    to_json_clauses = build_to_json_clauses(u, ns, excluded)
    from_json_clauses = build_from_json_clauses(u, ns, excluded)

    """

      # JSON helpers — used by table codegen for the paired `_type` and
      # value keys flatc emits.

      @doc false
      # flatc emits the union `_type` key as `"NONE"` (not omitted) when
      # the discriminator is 0, so match that to keep JSON comparisons
      # aligned. The value side stays nil and gets dropped by the
      # caller's `Map.reject`.
      def __to_json_type__(nil), do: "NONE"
      def __to_json_type__({variant, _value}), do: Atom.to_string(variant)

      @doc false
      def __to_json_value__(nil), do: nil
    #{to_json_clauses}
      @doc false
      def __from_json__(nil, _value), do: nil
      def __from_json__("NONE", _value), do: nil
    #{from_json_clauses}
    """
  end

  defp build_verify_funs(u, schema, ns, excluded) do
    verify_clauses = build_verify_clauses(u, schema, ns, excluded)

    """

      @doc false
      def __verify_variant__(_buf, 0, _abs_pos, _depth, _budget), do: :ok
    #{verify_clauses}  def __verify_variant__(_buf, disc, _abs_pos, _depth, _budget), do: {:error, {:unknown_union_variant, disc}, []}
    """
  end

  defp excluded?({:table, fqn}, excluded), do: fqn in excluded
  defp excluded?(_type, _excluded), do: false

  defp excluded_message(name),
    do: inspect("union member #{name} is excluded from the generated code")

  defp build_type_spec(u, _schema, ns, excluded) do
    parts =
      for {name, type, _disc} <- u.variants, not excluded?(type, excluded) do
        "{#{inspect(name)}, #{variant_type_t(type, ns)}}"
      end

    Enum.join(["nil" | parts], " | ")
  end

  defp variant_type_t({:table, fqn}, ns), do: "#{fqn_to_module(fqn, ns)}.t()"
  defp variant_type_t({:struct, fqn}, ns), do: "#{fqn_to_module(fqn, ns)}.t()"
  defp variant_type_t(:string, _ns), do: "String.t()"

  # An excluded variant gets no clause: every caller builds the value
  # first, which throws, so the clause could never be reached (and
  # dialyzer would say so).
  defp build_disc_clauses(u, excluded) do
    for {name, type, disc} <- u.variants, not excluded?(type, excluded), into: "" do
      "  def discriminator(#{inspect(name)}), do: #{disc}\n"
    end
  end

  # flatc permits two variants sharing one discriminator value; the
  # first declaration wins on the read side (same as a C++ enum with
  # duplicate enumerators). Dedup keeps the generated clause heads
  # from triggering "this clause cannot match" warnings.
  defp dedup_by_disc(variants), do: Enum.uniq_by(variants, fn {_name, _type, disc} -> disc end)

  defp build_atom_clauses(u) do
    u.variants
    |> dedup_by_disc()
    |> Enum.map_join("", fn {name, _type, disc} ->
      "  def variant_atom(#{disc}), do: #{inspect(name)}\n"
    end)
  end

  defp build_decode_clauses(u, _schema, ns, excluded) do
    u.variants
    |> dedup_by_disc()
    |> Enum.map_join("", fn {name, type, disc} ->
      # Only table variants consume the decode limits.
      {body, limit_params} =
        case type do
          {:table, fqn} ->
            if fqn in excluded do
              # Travels the same way a decode limit does: thrown, and
              # returned by the generated `decode/2` as `{:error, _}`.
              {"throw({:flatbuf_limit, {:excluded_union_member, #{inspect(name)}}})",
               "_depth, _budget"}
            else
              {"{#{inspect(name)}, #{fqn_to_module(fqn, ns)}.decode_at(buf, abs_pos, depth, budget)}",
               "depth, budget"}
            end

          {:struct, fqn} ->
            {"{#{inspect(name)}, #{fqn_to_module(fqn, ns)}.decode_at(buf, abs_pos)}",
             "_depth, _budget"}

          :string ->
            {"{#{inspect(name)}, Wire.read_string_at(buf, abs_pos)}", "_depth, _budget"}
        end

      head =
        if excluded?(type, excluded), do: "_buf, #{disc}, _abs_pos", else: "buf, #{disc}, abs_pos"

      "  def decode_variant(#{head}, #{limit_params}), do: #{body}\n"
    end)
  end

  defp build_build_clauses(u, schema, ns, excluded) do
    u.variants
    |> Enum.map_join("", fn {name, type, _disc} ->
      body =
        case type do
          {:table, fqn} ->
            if fqn in excluded,
              do: "throw({:excluded_union_member, #{inspect(name)}})",
              else: "#{fqn_to_module(fqn, ns)}.build(b, value)"

          {:struct, fqn} ->
            %SchemaStruct{align: al} = Schema.get(schema, fqn)
            "Wire.create_struct(b, #{fqn_to_module(fqn, ns)}.encode(value), #{al})"

          :string ->
            "Wire.create_string(b, value)"
        end

      head =
        if excluded?(type, excluded),
          do: "_b, #{inspect(name)}, _value",
          else: "b, #{inspect(name)}, value"

      "  def build_variant(#{head}), do: #{body}\n"
    end)
  end

  defp build_to_json_clauses(u, ns, excluded) do
    u.variants
    |> Enum.map_join("", fn {name, type, _disc} ->
      {var, expr} =
        case type do
          {:table, fqn} ->
            if fqn in excluded,
              do: {"_value", "raise(ArgumentError, #{excluded_message(name)})"},
              else: {"value", "#{fqn_to_module(fqn, ns)}.__to_json_map__(value)"}

          {:struct, fqn} ->
            {"value", "#{fqn_to_module(fqn, ns)}.__to_json_map__(value)"}

          :string ->
            {"value", "value"}
        end

      "  def __to_json_value__({#{inspect(name)}, #{var}}), do: #{expr}\n"
    end)
  end

  defp build_from_json_clauses(u, ns, excluded) do
    u.variants
    |> Enum.map_join("", fn {name, type, _disc} ->
      {var, expr} =
        case type do
          {:table, fqn} ->
            if fqn in excluded,
              do: {"_value", "raise(ArgumentError, #{excluded_message(name)})"},
              else:
                {"value",
                 "{#{inspect(name)}, #{fqn_to_module(fqn, ns)}.__from_json_map__(value)}"}

          {:struct, fqn} ->
            {"value", "{#{inspect(name)}, #{fqn_to_module(fqn, ns)}.__from_json_map__(value)}"}

          :string ->
            {"value", "{#{inspect(name)}, value}"}
        end

      "  def __from_json__(#{inspect(Atom.to_string(name))}, #{var}), do: #{expr}\n"
    end)
  end

  defp build_verify_clauses(u, schema, ns, excluded) do
    u.variants
    |> dedup_by_disc()
    |> Enum.map_join("", fn {name, type, disc} ->
      # Only the table variant recurses with `depth - 1`; struct and
      # string variants ignore depth, so underscore it on those clauses
      # to keep the compiler quiet. Every clause wraps its result in
      # `Wire.verify_path/2` so the error path gains the variant atom;
      # the calling table prepends the field name on top.
      {expr, limit_params} =
        case type do
          {:table, fqn} ->
            {"#{fqn_to_module(fqn, ns)}.__verify_at__(buf, abs_pos, depth, budget)",
             "depth, budget"}

          {:struct, fqn} ->
            %SchemaStruct{size: size} = Schema.get(schema, fqn)
            {"Wire.verify_bounds(buf, abs_pos, #{size})", "_depth, _budget"}

          :string ->
            {"Wire.verify_string_at(buf, abs_pos)", "_depth, _budget"}
        end

      if excluded?(type, excluded) do
        "  def __verify_variant__(_buf, #{disc}, _abs_pos, _depth, _budget), " <>
          "do: {:error, {:excluded_union_member, #{inspect(name)}}, [#{inspect(name)}]}\n"
      else
        "  def __verify_variant__(buf, #{disc}, abs_pos, #{limit_params}), " <>
          "do: Wire.verify_path(#{expr}, #{inspect(name)})\n"
      end
    end)
  end

  defp fqn_to_module(fqn, ns), do: Naming.module_name(fqn, ns)
end
