defmodule Flatbuf.Codegen do
  @moduledoc """
  Entry point for code generation.

  Given one or more resolved `%Flatbuf.Schema{}`s and options, produces
  a list of `{module_name, source}` pairs. Two output shapes exist:

    * the default *multi-module* output — the Wire helper plus one
      module per enum, struct, union, and table, with tables and
      structs decoding into Elixir structs;
    * the *single-module* output (`:single_module`) — one module
      holding every function, with tables and structs decoding into
      plain maps. See `Flatbuf.Codegen.SingleModule`.
  """

  alias Flatbuf.Codegen
  alias Flatbuf.Codegen.Naming
  alias Flatbuf.Schema
  alias Flatbuf.Schema.Table

  @type nicety :: :behaviour | :jason

  @type options :: [
          wire_module: module(),
          namespace: String.t() | nil,
          niceties: [nicety()],
          json: boolean(),
          verify: boolean(),
          accessors: boolean(),
          moduledoc: boolean(),
          single_module: module() | nil,
          roots: [String.t()] | nil,
          exclude: [String.t()] | nil
        ]

  @type artifact :: {module(), String.t()}

  @typedoc """
  Why a set of schemas cannot be generated with the given options.

    * `{:name_collision, name, fqns}` — several distinct schema types
      would be emitted under the same Elixir name (a module name with
      `:namespace`, a function-name stem with `:single_module`).
    * `{:unknown_root, name}` — a `:roots` entry names no table.
    * `{:unknown_exclude, name}` — an `:exclude` entry names no table.
    * `{:invalid_option, message}` — an option combination that makes
      no sense (e.g. niceties in single-module mode).
  """
  @type error ::
          {:name_collision, String.t(), [String.t()]}
          | {:unknown_root, String.t()}
          | {:unknown_exclude, String.t()}
          | {:invalid_option, String.t()}

  @doc """
  Generate all artifacts for one schema. See `generate_all/2`.
  """
  @spec generate(Schema.t(), options()) :: [artifact()]
  def generate(%Schema{} = schema, opts), do: generate_all([schema], opts)

  @doc """
  Generate all artifacts for a list of schemas as one unit.

  A type reachable from several schemas (through `include`) is emitted
  once; the first schema that declares it wins. The Wire helper is
  emitted once and sized for the whole set.

  Raises `ArgumentError` if `validate/2` rejects the schemas/options.

  Options:

    * `:wire_module` — module name for the emitted wire helper
      (required unless `:single_module` is set). Every generated
      table aliases this module.
    * `:namespace` (optional) — string like `"Arrow.Ipc.Flatbuf"`. When
      set, every generated module's name uses the override as its
      root, with the schema type's short name appended. The original
      namespace in the `.fbs` file is ignored.
    * `:niceties` (optional, default `[]`) — list of atoms enabling
      opt-in protocols/behaviours on every generated table:
        * `:behaviour` — `@behaviour Flatbuf.Table`.
        * `:jason` — `@derive Jason.Encoder` on the table struct.
    * `:json` (default `true`) — emit `to_json/1` / `from_json/1` and
      their helpers.
    * `:verify` (default `true`) — emit `verify/2` /
      `verify_size_prefixed/2` and the verifier helpers.
    * `:accessors` (default `true`) — emit the public position-level
      readers (`decode_field_<name>/2`, `find_<field>_by_<key>/3`,
      `<field>_as_<type>/2`, union `decode_variant/3`). When `false`
      the field readers are private.
    * `:moduledoc` (default `true`) — `false` emits `@moduledoc false`
      on every generated module.
    * `:single_module` (optional) — a module name; switches to the
      single-module, map-based output. `:wire_module`, `:namespace`,
      and `:accessors` are ignored in that mode and `:niceties` must
      be empty.
    * `:roots` (optional, single-module mode only) — list of table
      names (short or fully qualified) to expose as public
      `decode_*`/`encode_*`/`verify_*` entry points. Everything not
      reachable from them is left out. Default: every table.
    * `:exclude` (optional, single-module mode only) — list of table
      names (short or fully qualified) to leave out, together with
      everything only they reach. A union member of an excluded table
      decodes to `{:error, {:excluded_union_member, variant}}` and is
      the same error on encode. A table that a kept table's field
      refers to directly cannot be excluded.

  Helpers that no generated code needs under the chosen options — the
  verifier primitives, the FNV hashes backing the `(hash: …)`
  attribute when no field uses it, the keyed-lookup binary search —
  are left out of the Wire module.
  """
  @spec generate_all([Schema.t()], options()) :: [artifact()]
  def generate_all(schemas, opts) when is_list(schemas) do
    case validate(schemas, opts) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, format_error(reason)
    end

    artifacts =
      case Keyword.get(opts, :single_module) do
        nil -> generate_multi(schemas, opts)
        module -> [Codegen.SingleModule.generate(schemas, module, opts)]
      end

    Enum.map(artifacts, fn {mod, source} -> {mod, format_source(source)} end)
  end

  @doc """
  Check that `schemas` can be generated with `opts` without two
  distinct types landing on the same Elixir name.
  """
  @spec validate([Schema.t()], options()) :: :ok | {:error, error()}
  def validate(schemas, opts) when is_list(schemas) do
    case Keyword.get(opts, :single_module) do
      nil ->
        ns = Keyword.get(opts, :namespace)

        cond do
          Keyword.get(opts, :roots) ->
            {:error,
             {:invalid_option, "roots only apply to single-module output (set :single_module)"}}

          Keyword.get(opts, :exclude) not in [nil, []] ->
            {:error,
             {:invalid_option,
              "exclude only applies to single-module output (set :single_module)"}}

          true ->
            schemas
            |> all_type_names()
            |> first_collision(&Naming.module_name(&1, ns))
        end

      _module ->
        Codegen.SingleModule.validate(schemas, opts)
    end
  end

  @doc """
  Human-readable rendering of a `validate/2` error.
  """
  @spec format_error(error()) :: String.t()
  def format_error({:name_collision, name, fqns}) do
    "schema types #{Enum.map_join(fqns, ", ", &inspect/1)} would all be generated as " <>
      "#{name}; they differ only by namespace, so the short names collide. " <>
      "Rename one of them or generate them separately."
  end

  def format_error({:unknown_root, name}),
    do: "root #{inspect(name)} does not name a table in the given schemas"

  def format_error({:unknown_exclude, name}),
    do: "exclude #{inspect(name)} does not name a table in the given schemas"

  def format_error({:invalid_option, message}), do: message

  @doc false
  # Every distinct type FQN across the schemas, sorted.
  @spec all_type_names([Schema.t()]) :: [String.t()]
  def all_type_names(schemas) do
    schemas |> Enum.flat_map(&Map.keys(&1.types)) |> Enum.uniq() |> Enum.sort()
  end

  @doc false
  # `:ok`, or the first group of FQNs that `namer` maps to one name.
  @spec first_collision([String.t()], (String.t() -> String.t())) ::
          :ok | {:error, {:name_collision, String.t(), [String.t()]}}
  def first_collision(fqns, namer) do
    fqns
    |> Enum.group_by(namer)
    |> Enum.sort()
    |> Enum.find(fn {_name, group} -> match?([_, _ | _], group) end)
    |> case do
      nil -> :ok
      {name, group} -> {:error, {:name_collision, name, group}}
    end
  end

  @doc false
  # The `@moduledoc` line for a generated module: the given text, or
  # `@moduledoc false` under `moduledoc: false`. Multi-line text
  # becomes a heredoc indented for a module body.
  @spec moduledoc(keyword(), String.t()) :: String.t()
  def moduledoc(opts, text) do
    cond do
      not Keyword.get(opts, :moduledoc, true) ->
        "@moduledoc false"

      String.contains?(text, "\n") ->
        body =
          text
          |> String.split("\n")
          |> Enum.map_join("\n", fn
            "" -> ""
            line -> "  " <> line
          end)

        "@moduledoc \"\"\"\n" <> body <> "\n  \"\"\""

      true ->
        "@moduledoc #{inspect(text)}"
    end
  end

  @doc false
  # Per-type artifacts (no Wire module) for every type across
  # `schemas`, first declaration wins. Shared by both output shapes.
  @spec generate_types([Schema.t()], keyword()) :: [artifact()]
  def generate_types(schemas, opts) do
    schemas
    |> Enum.flat_map(fn schema ->
      enums = Enum.map(Schema.enums(schema), &Codegen.Enum.generate(&1, opts))
      structs = Enum.map(Schema.structs(schema), &Codegen.Struct.generate(&1, schema, opts))
      unions = Enum.map(Schema.unions(schema), &Codegen.Union.generate(&1, schema, opts))
      tables = Enum.map(Schema.tables(schema), &Codegen.Table.generate(&1, schema, opts))
      enums ++ structs ++ unions ++ tables
    end)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  defp generate_multi(schemas, opts) do
    type_opts = [
      wire_module: Keyword.fetch!(opts, :wire_module),
      namespace: Keyword.get(opts, :namespace),
      niceties: Keyword.get(opts, :niceties, []),
      json: Keyword.get(opts, :json, true),
      verify: Keyword.get(opts, :verify, true),
      accessors: Keyword.get(opts, :accessors, true),
      moduledoc: Keyword.get(opts, :moduledoc, true)
    ]

    wire_opts = [
      moduledoc: type_opts[:moduledoc],
      verify: type_opts[:verify],
      hash: uses_hash?(schemas),
      search: type_opts[:accessors] and uses_keyed_lookup?(schemas)
    ]

    [
      Codegen.Wire.generate(type_opts[:wire_module], wire_opts)
      | generate_types(schemas, type_opts)
    ]
  end

  # True when some table field carries the `(hash: "…")` attribute —
  # the only thing that makes generated code call the FNV helpers.
  defp uses_hash?(schemas) do
    any_table_field?(schemas, fn _schema, f -> is_binary(Map.get(f.attributes, :hash)) end)
  end

  # True when some table has a vector of tables whose element type
  # declares a `(key)` field — those get a binary-search accessor.
  defp uses_keyed_lookup?(schemas) do
    any_table_field?(schemas, fn schema, f ->
      with {:vector, {:table, fqn}} <- f.type,
           %Table{fields: fields} <- Schema.get(schema, fqn) do
        Enum.any?(fields, &Map.get(&1.attributes, :key, false))
      else
        _ -> false
      end
    end)
  end

  defp any_table_field?(schemas, fun) do
    Enum.any?(schemas, fn schema ->
      schema |> Schema.tables() |> Enum.any?(fn t -> Enum.any?(t.fields, &fun.(schema, &1)) end)
    end)
  end

  # Pipe each emitted source through `Code.format_string!/1`. The
  # template-and-EEx flavor of codegen here happily produces
  # inconsistent indentation, bracketed keyword lists, and
  # 700-char-wide type specs — running the formatter once at the
  # end is much cheaper than getting every emit site to do the
  # right thing.
  defp format_source(source) do
    IO.iodata_to_binary([Code.format_string!(source), ?\n])
  end
end
