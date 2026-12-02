defmodule Flatbuf.Codegen.SingleModule do
  @moduledoc """
  Emits every schema type into ONE module, decoding tables and structs
  into plain maps instead of Elixir structs.

  Each module the BEAM loads carries a fixed cost (loader work, code
  server entry, literal area, export table), which adds up on embedded
  targets when a schema set turns into dozens of small modules. This
  mode trades the per-type module namespace for per-type function
  names inside a single module:

      MyApp.Fb.decode_message(binary)   #=> {:ok, %{version: :V5, ...}}
      MyApp.Fb.encode_message(map)      #=> {:ok, binary}
      MyApp.Fb.verify_message(binary)   #=> :ok
      MyApp.Fb.metadata_version_value(:V5)

  ## How it is built

  The output is *derived from* the regular multi-module generators
  rather than written by a second set of templates: every type module
  and the Wire helper are generated as usual, parsed, and rewritten —
  definitions and cross-module calls are renamed to module-local
  functions, `%__MODULE__{}` literals become bare maps, and the Wire
  helpers are folded in as private `wire_*` functions. Encoding,
  decoding, defaults, and unknown enum/union handling are therefore
  the same code as in the multi-module output by construction.

  A reachability pass then drops every private function no public
  entry point can reach, so the module contains nothing the chosen
  options (`:json`, `:verify`, `:roots`) leave unused — and compiles
  without unused-function warnings.

  ## Naming

  `<type>` is the snake_cased short type name (`RecordBatch` →
  `record_batch`).

    * tables: `decode_<type>/1,2`, `decode_size_prefixed_<type>/1,2`,
      `encode_<type>/1`, `encode_size_prefixed_<type>/1`,
      `build_<type>/2`, `verify_<type>/1,2`,
      `verify_size_prefixed_<type>/1,2`, `to_json_<type>/1`,
      `from_json_<type>/1`, and `file_identifier_<type>/0` /
      `file_extension_<type>/0` when the schema declares them;
    * enums: `<type>_value/1`, `<type>_from_value/1`, `<type>_values/0`;
    * types: `<type>_t()` for every table, struct, enum, and union;
    * builder: `new_builder/0` and `finish/2,3` for use with the
      `build_<type>/2` functions.

  Everything else is private. Two schema types whose short names map
  to the same `<type>` are rejected with a `:name_collision` error.
  """

  alias Flatbuf.Codegen
  alias Flatbuf.Codegen.Naming
  alias Flatbuf.Schema
  alias Flatbuf.Schema.Enum, as: SchemaEnum
  alias Flatbuf.Schema.Struct, as: SchemaStruct
  alias Flatbuf.Schema.Table
  alias Flatbuf.Schema.Union

  # The intermediate per-type modules are generated under this
  # namespace (and alias this Wire module) so that a schema type named
  # like an Elixir module — `Map`, `List`, `Enum` — is never confused
  # with it during rewriting. Neither name is ever emitted: every
  # reference is rewritten to a local call.
  @namespace "Flatbuf.Codegen.SingleModule.Types"
  @wire_module Flatbuf.Codegen.SingleModule.Wire

  # Multi-module function name → public single-module name pattern.
  @table_public ~w(decode decode_size_prefixed encode encode_size_prefixed build verify
                   verify_size_prefixed to_json from_json file_identifier file_extension)a

  @enum_public [value: "value", from_value: "from_value", all: "values"]

  # Hand-written public surface on top of the folded-in Wire helpers.
  @extra_source ~S'''
  defmodule Extra do
    @doc """
    Create an empty builder for the `build_*` functions.

    `build_<type>(builder, value)` writes one table (and everything it
    references) and returns `{builder, addr}`; pass the root table's
    `addr` to `finish/3` to get the buffer. The `encode_<type>/1`
    functions do all of that in one call.
    """
    @spec new_builder() :: map()
    def new_builder, do: Wire.new_builder()

    @doc """
    Finish `builder` with the table at `root_addr` as the buffer root
    and return the buffer.

    Options: `:file_identifier` (a 4-byte binary written after the root
    offset) and `:size_prefix` (`true` prepends the u32 buffer size).
    """
    @spec finish(map(), non_neg_integer(), keyword()) :: binary()
    def finish(builder, root_addr, opts \\ []) do
      builder |> Wire.finish(root_addr, opts) |> Wire.to_binary()
    end
  end
  '''

  @builder_default "%{bytes: [], size: 0, minalign: 1, current_object: nil, string_cache: %{}, vtables: %{}}"

  @type fun_key :: {atom(), arity()}

  # ---------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------

  @doc """
  Check the schemas/options can be emitted as one module: no niceties,
  every `:roots` entry names a table, and no two types (or their
  public functions) share a name.
  """
  @spec validate([Schema.t()], keyword()) :: :ok | {:error, Codegen.error()}
  def validate(schemas, opts) do
    types = type_index(schemas)

    with :ok <- validate_niceties(Keyword.get(opts, :niceties, [])),
         :ok <- Codegen.first_collision(Enum.map(types, & &1.fqn), &stem/1),
         :ok <- Codegen.first_collision(Enum.map(types, & &1.fqn), &camel/1),
         {:ok, _roots} <- resolve_roots(types, Keyword.get(opts, :roots)) do
      public_name_collision(types)
    end
  end

  defp validate_niceties([]), do: :ok

  defp validate_niceties(niceties) do
    {:error,
     {:invalid_option,
      "niceties #{inspect(niceties)} are not available in single-module mode " <>
        "(it emits plain maps and functions, not struct modules)"}}
  end

  # Distinct stems can still produce one function name across kinds
  # (a table `Value` and an enum `Decode` both want `decode_value`).
  defp public_name_collision(types) do
    types
    |> Enum.flat_map(fn type -> Enum.map(public_names(type), &{&1, type.fqn}) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.find(fn {_name, fqns} -> match?([_, _ | _], fqns) end)
    |> case do
      nil -> :ok
      {name, fqns} -> {:error, {:name_collision, "function #{name}", fqns}}
    end
  end

  defp public_names(%{kind: :table, stem: stem}),
    do: Enum.map(@table_public, &"#{&1}_#{stem}")

  defp public_names(%{kind: :enum, stem: stem}),
    do: Enum.map(@enum_public, fn {_fun, suffix} -> "#{stem}_#{suffix}" end)

  defp public_names(_type), do: []

  # ---------------------------------------------------------------------
  # Generation
  # ---------------------------------------------------------------------

  @doc """
  Generate the single module for `schemas`. Returns `{module, source}`
  (unformatted; `Flatbuf.Codegen.generate_all/2` runs the formatter).
  """
  @spec generate([Schema.t()], module(), keyword()) :: {module(), String.t()}
  def generate(schemas, module, opts) when is_atom(module) do
    types = type_index(schemas)
    {:ok, roots} = resolve_roots(types, Keyword.get(opts, :roots))

    type_opts = [
      wire_module: @wire_module,
      namespace: @namespace,
      niceties: [],
      json: Keyword.get(opts, :json, true),
      verify: Keyword.get(opts, :verify, true),
      accessors: false,
      moduledoc: false
    ]

    by_module = Map.new(types, &{&1.module, &1})

    units =
      schemas
      |> Codegen.generate_types(type_opts)
      |> Enum.map(fn {mod, source} -> {Map.fetch!(by_module, mod), source} end)
      |> Kernel.++([
        {%{kind: :extra, stem: nil, fqn: nil, module: nil}, @extra_source},
        {%{kind: :wire, stem: nil, fqn: nil, module: @wire_module},
         @wire_module |> Codegen.Wire.generate(moduledoc: false) |> elem(1)}
      ])
      |> Enum.map(fn {type, source} -> {type, module_forms(source)} end)

    ctx = %{by_module: by_module, roots: roots}

    items =
      Enum.flat_map(units, fn {type, forms} -> rewrite_unit(type, forms, ctx) end)

    funs = for {:fun, fun} <- items, do: fun
    check_unique!(funs)
    live = reachable(funs)

    kept =
      items
      |> Enum.filter(fn
        {:fun, fun} -> is_map_key(live, fun.key)
        {:type, _owner, _ast} -> true
      end)
      |> strip_unused_defaults()

    live_owners = for {:fun, fun} <- kept, into: MapSet.new(), do: fun.owner

    body =
      kept
      |> Enum.reject(fn
        {:type, owner, _ast} -> not MapSet.member?(live_owners, owner)
        _ -> false
      end)
      |> Enum.map_join("\n\n", &render_item/1)

    source = """
    defmodule #{inspect(module)} do
      #{Codegen.moduledoc(opts, moduledoc_text(types, live_owners))}

    #{header(kept)}
    #{body}
    end
    """

    {module, source}
  end

  defp moduledoc_text(types, live_owners) do
    names =
      for %{kind: :table} = type <- types, MapSet.member?(live_owners, type.fqn) do
        "#{type.fqn} (`#{type.stem}`)"
      end

    "Generated FlatBuffers code (single-module output). Do not edit.\n\n" <>
      "Tables decode to plain maps. See the `decode_*`, `encode_*`, and\n" <>
      "`verify_*` functions; generated from:\n\n" <>
      Enum.map_join(names, "\n", &"  * #{&1}")
  end

  # `import Bitwise` only when a surviving function uses its operators
  # (bit_flags enums), and an inline hint for the surviving scalar
  # readers — mirroring the `@compile` the Wire module carries.
  defp header(kept) do
    funs = for {:fun, fun} <- kept, do: fun

    bitwise? =
      Enum.any?(funs, fn fun ->
        Enum.any?(fun.clauses, fn clause ->
          {_ast, found?} =
            Macro.prewalk(clause, false, fn
              {op, _, [_, _]} = node, _acc when op in [:|||, :&&&] -> {node, true}
              node, acc -> {node, acc}
            end)

          found?
        end)
      end)

    inline =
      for %{key: {name, arity}, inline?: true} <- funs, do: "#{name}: #{arity}"

    Enum.join(
      [
        if(bitwise?, do: "  import Bitwise\n", else: ""),
        if(inline != [], do: "  @compile {:inline, #{Enum.join(inline, ", ")}}\n", else: "")
      ],
      "\n"
    )
  end

  # ---------------------------------------------------------------------
  # Type index and naming
  # ---------------------------------------------------------------------

  # One entry per distinct type across the schemas (first declaration
  # wins, as in `Codegen.generate_types/2`).
  defp type_index(schemas) do
    schemas
    |> Enum.flat_map(&Map.values(&1.types))
    |> Enum.uniq_by(& &1.name)
    |> Enum.sort_by(& &1.name)
    |> Enum.map(fn record ->
      %{
        fqn: record.name,
        kind: kind(record),
        stem: stem(record.name),
        short_name: record.short_name,
        module: Module.concat([Naming.module_name(record.name, @namespace)])
      }
    end)
  end

  defp kind(%Table{}), do: :table
  defp kind(%SchemaStruct{}), do: :struct
  defp kind(%SchemaEnum{}), do: :enum
  defp kind(%Union{}), do: :union

  defp stem(fqn), do: fqn |> String.split(".") |> List.last() |> Macro.underscore()

  # The intermediate module's short name; `FooBar` and `Foo_Bar` have
  # distinct stems but camelize to the same module.
  defp camel(fqn), do: fqn |> String.split(".") |> List.last() |> Macro.camelize()

  # `nil` roots means every table is a root.
  defp resolve_roots(types, nil), do: {:ok, for(%{kind: :table} = t <- types, do: t.fqn)}

  defp resolve_roots(types, roots) when is_list(roots) do
    Enum.reduce_while(roots, {:ok, []}, fn name, {:ok, acc} ->
      case Enum.find(types, &(&1.kind == :table and name in [&1.fqn, &1.short_name])) do
        nil -> {:halt, {:error, {:unknown_root, name}}}
        type -> {:cont, {:ok, [type.fqn | acc]}}
      end
    end)
  end

  # The module-local name of multi-module function `fun` of `type`, and
  # whether it is public.
  defp local_name(%{kind: :wire}, fun, _ctx), do: {:"wire_#{fun}", false}
  defp local_name(%{kind: :extra}, fun, _ctx), do: {fun, true}

  defp local_name(%{kind: :table, stem: stem, fqn: fqn} = type, fun, ctx) do
    if fun in @table_public and fqn in ctx.roots do
      {:"#{fun}_#{stem}", true}
    else
      private_name(type, fun)
    end
  end

  defp local_name(%{kind: :enum, stem: stem} = type, fun, _ctx) do
    case Keyword.fetch(@enum_public, fun) do
      {:ok, suffix} -> {:"#{stem}_#{suffix}", true}
      :error -> private_name(type, fun)
    end
  end

  defp local_name(type, fun, _ctx), do: private_name(type, fun)

  defp private_name(%{stem: stem}, fun) do
    {:"#{stem}__#{fun |> Atom.to_string() |> String.trim("_")}", false}
  end

  defp type_name(%{stem: stem}, :t), do: :"#{stem}_t"
  defp type_name(%{stem: stem}, name), do: :"#{stem}_#{name}"

  # ---------------------------------------------------------------------
  # Parsing
  # ---------------------------------------------------------------------

  # Parse the way the formatter does (literals wrapped with their
  # metadata, escapes untouched) so `Code.quoted_to_algebra/1` can
  # print the rewritten forms back faithfully — heredocs, sigils,
  # number bases, and `do:` vs `do … end` all survive.
  defp parse!(source) do
    Code.string_to_quoted!(source,
      literal_encoder: &{:ok, {:__block__, &2, [&1]}},
      token_metadata: true,
      unescape: false
    )
  end

  defp module_forms(source) do
    {:defmodule, _, [_alias, [{_do, body}]]} = parse!(source)

    case body do
      {:__block__, _, forms} -> forms
      form -> [form]
    end
  end

  # ---------------------------------------------------------------------
  # Rewriting one source module into items
  # ---------------------------------------------------------------------

  # Returns `{:fun, %{...}}` and `{:type, owner, ast}` items in source
  # order. Attributes preceding a definition (`@doc`, `@spec`) travel
  # with it.
  defp rewrite_unit(type, forms, ctx) do
    defs =
      for {kind, _, [head | _]} <- forms, kind in [:def, :defp], uniq: true do
        head |> head_call() |> elem(0)
      end

    type_names =
      for {:@, _, [{:type, _, [{:"::", _, [{name, _, _} | _]}]}]} <- forms, do: name

    renames =
      Map.new(defs, fn name -> {name, elem(local_name(type, name, ctx), 0)} end)
      |> Map.merge(Map.new(type_names, &{&1, type_name(type, &1)}))

    env = Map.merge(ctx, %{type: type, renames: renames})
    inline = inline_hints(forms)

    {items, _pending} =
      Enum.reduce(forms, {[], []}, fn form, {items, pending} ->
        case classify(form) do
          :drop ->
            {items, pending}

          :attr ->
            {items, [form | pending]}

          :type ->
            {[{:type, type.fqn, rewrite(form, env)} | items], pending}

          {:def, kind, name, arity, defaults} ->
            {public?, new_kind} = visibility(type, name, kind, ctx)
            attrs = pending |> Enum.reverse() |> attrs_for(public?) |> Enum.map(&rewrite(&1, env))
            clause = form |> rewrite(env) |> put_elem(0, new_kind)

            fun = %{
              key: {Map.fetch!(renames, name), arity},
              min_arity: arity - defaults,
              owner: type.fqn,
              public?: public?,
              inline?: {name, arity} in inline,
              attrs: attrs,
              clauses: [clause]
            }

            {add_clause(items, fun), []}
        end
      end)

    Enum.reverse(items)
  end

  # Consecutive clauses of one function merge into a single item.
  defp add_clause([{:fun, %{key: key} = prev} | rest], %{key: key} = fun) do
    merged = %{
      prev
      | clauses: prev.clauses ++ fun.attrs ++ fun.clauses,
        min_arity: min(prev.min_arity, fun.min_arity)
    }

    [{:fun, merged} | rest]
  end

  defp add_clause(items, fun), do: [{:fun, fun} | items]

  defp classify({:@, _, [{name, _, _}]}) when name in [:doc, :spec], do: :attr
  defp classify({:@, _, [{:type, _, _}]}), do: :type

  defp classify({kind, _, [head | _]}) when kind in [:def, :defp] do
    {name, args} = head_call(head)

    defaults =
      Enum.count(args, fn
        {:\\, _, _} -> true
        _ -> false
      end)

    {:def, kind, name, length(args), defaults}
  end

  # `@moduledoc`, `alias`, `import`, `defstruct`, `@compile`, and the
  # Wire module's nested `defmodule Builder`.
  defp classify(_form), do: :drop

  defp head_call({:when, _, [call | _]}), do: head_call(call)
  defp head_call({name, _, args}) when is_atom(name), do: {name, args || []}

  defp visibility(type, name, kind, ctx) do
    {_new_name, public?} = local_name(type, name, ctx)
    public? = public? and kind == :def
    {public?, if(public?, do: :def, else: :defp)}
  end

  # Private functions cannot carry `@doc` (the compiler warns that it
  # is discarded); `@spec` is fine on both.
  defp attrs_for(attrs, true), do: attrs

  defp attrs_for(attrs, false) do
    Enum.reject(attrs, &match?({:@, _, [{:doc, _, _}]}, &1))
  end

  # The `{name, arity}` pairs a source module lists under
  # `@compile {:inline, …}` (the Wire module's scalar readers), so the
  # same hint can be re-emitted for the ones that survive.
  defp inline_hints(forms) do
    for {:@, _, [{:compile, _, [spec]}]} <- forms,
        {{:__block__, _, [name]}, {:__block__, _, [arity]}} <- inline_pairs(spec),
        is_atom(name) and is_integer(arity) do
      {name, arity}
    end
  end

  defp inline_pairs(spec) do
    {_ast, pairs} =
      Macro.prewalk(spec, [], fn
        {{:__block__, _, [_]}, {:__block__, _, [_]}} = pair, acc -> {pair, [pair | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reverse(pairs)
  end

  # ---------------------------------------------------------------------
  # AST rewrite
  # ---------------------------------------------------------------------

  defp rewrite(form, env) do
    Macro.prewalk(form, fn
      # `@doc "…"` — keep the text in step with the renamed functions.
      {:@, m, [{:doc, m2, [{:__block__, m3, [text]}]}]} when is_binary(text) ->
        {:@, m, [{:doc, m2, [{:__block__, m3, [rewrite_doc(text, env)]}]}]}

      # `@type t :: …` parses its left side as a variable.
      {:@, m, [{:type, m2, [{:"::", m3, [{name, m4, ctx} | rest]}]}]} when is_atom(ctx) ->
        {:@, m, [{:type, m2, [{:"::", m3, [{Map.fetch!(env.renames, name), m4, ctx} | rest]}]}]}

      # `def all, do: …` — a paren-less head is variable-shaped.
      {kind, m, [{name, m2, ctx} | rest]}
      when kind in [:def, :defp] and is_atom(name) and is_atom(ctx) ->
        {kind, m, [{Map.fetch!(env.renames, name), m2, ctx} | rest]}

      # `&Mod.fun/2` and `&fun/2`: the capture target is a zero-arg
      # call (remote) or a variable-shaped node (local).
      {:&, m, [{:/, m2, [target, arity]}]} ->
        {:&, m, [{:/, m2, [capture_target(target, env), arity]}]}

      # `%__MODULE__{…}` → `%{…}`; `%Builder{}` → the builder's fields.
      {:%, _, [{:__MODULE__, _, _}, map]} ->
        map

      {:%, _, [{:__aliases__, _, [:Builder]}, {:%{}, _, []}]} ->
        parse!(@builder_default)

      {:%, _, [{:__aliases__, _, [:Builder]}, map]} ->
        map

      {{:., _, [{:__aliases__, _, parts}, fun]}, m, args} = node when is_list(args) ->
        case remote_name(parts, fun, env) do
          nil -> node
          name -> {name, m, args}
        end

      {name, m, args} = node when is_atom(name) and is_list(args) ->
        case env.renames do
          %{^name => new_name} -> {new_name, m, args}
          _ -> node
        end

      node ->
        node
    end)
  end

  defp capture_target({{:., _, [{:__aliases__, _, parts}, fun]}, m, []} = node, env) do
    case remote_name(parts, fun, env) do
      nil -> node
      name -> {name, Keyword.drop(m, [:closing, :no_parens]), nil}
    end
  end

  defp capture_target({name, m, ctx} = node, env) when is_atom(name) and is_atom(ctx) do
    case env.renames do
      %{^name => new_name} -> {new_name, m, ctx}
      _ -> node
    end
  end

  defp capture_target(node, _env), do: node

  # The local replacement for `Parts.fun`, or nil when `Parts` is not
  # one of the modules being folded in (`Enum`, `Map`, `String`, …).
  defp remote_name([:Wire], fun, _env), do: :"wire_#{fun}"

  defp remote_name(parts, fun, env) do
    case Map.fetch(env.by_module, Module.concat(parts)) do
      {:ok, type} when fun == :t -> type_name(type, :t)
      {:ok, type} -> elem(local_name(type, fun, env), 0)
      :error -> nil
    end
  end

  # Doc text names functions the multi-module way (`verify/2`, `t()`).
  defp rewrite_doc(text, env) do
    text =
      Regex.replace(~r/`([a-z_]+[?!]?)\/(\d(?:,\d)*)`/, text, fn whole, name, arities ->
        case Enum.find(env.renames, fn {old, _new} -> Atom.to_string(old) == name end) do
          nil -> whole
          {_old, new} -> "`#{new}/#{arities}`"
        end
      end)

    case env.renames do
      %{t: type_name} -> Regex.replace(~r/(?<![\w.])t\(\)/, text, "#{type_name}()")
      _ -> text
    end
  end

  # ---------------------------------------------------------------------
  # Reachability
  # ---------------------------------------------------------------------

  defp check_unique!(funs) do
    funs
    |> Enum.group_by(& &1.key)
    |> Enum.each(fn
      {_key, [_]} ->
        :ok

      {{name, arity}, dups} ->
        raise ArgumentError,
              "single-module output would define #{name}/#{arity} more than once " <>
                "(from #{dups |> Enum.map(&inspect(&1.owner)) |> Enum.uniq() |> Enum.join(", ")}); " <>
                "rename one of the schema types"
    end)
  end

  # Keys of every function reachable from a public one, as a map used
  # as a set (a `MapSet` threaded through the recursive walk trips
  # dialyzer's opaqueness checks).
  defp reachable(funs) do
    # A function with default arguments answers to several arities.
    lookup =
      for fun <- funs, {name, arity} = fun.key, a <- fun.min_arity..arity, into: %{} do
        {{name, a}, fun.key}
      end

    by_key = Map.new(funs, &{&1.key, &1})
    roots = for %{public?: true} = fun <- funs, do: fun.key
    walk(roots, %{}, by_key, lookup)
  end

  defp walk([], seen, _by_key, _lookup), do: seen

  defp walk([key | rest], seen, by_key, lookup) do
    if is_map_key(seen, key) do
      walk(rest, seen, by_key, lookup)
    else
      fun = Map.fetch!(by_key, key)

      next =
        (fun.attrs ++ fun.clauses)
        |> Enum.flat_map(&local_refs/1)
        |> Enum.flat_map(fn ref -> List.wrap(Map.get(lookup, ref)) end)

      walk(next ++ rest, Map.put(seen, key, true), by_key, lookup)
    end
  end

  # Every `{name, arity}` a form might call locally: plain calls, the
  # right-hand side of a pipe (one extra argument), and `&name/arity`
  # captures. Over-approximates (any call-shaped node counts), which
  # is harmless — unknown names are filtered against the definitions.
  defp local_refs(form) do
    piped =
      Macro.prewalk(form, fn
        {:|>, m, [left, {name, m2, args}]} when is_atom(name) and is_list(args) ->
          {:__piped__, m, [left, {name, m2, [nil | args]}]}

        node ->
          node
      end)

    {_ast, refs} =
      Macro.prewalk(piped, [], fn
        {:&, _, [{:/, _, [{name, _, ctx}, arity]}]} = node, acc
        when is_atom(name) and is_atom(ctx) ->
          {node, [{name, literal(arity)} | acc]}

        {name, _, args} = node, acc when is_atom(name) and is_list(args) ->
          {node, [{name, length(args)} | acc]}

        node, acc ->
          {node, acc}
      end)

    refs
  end

  # A private function whose optional arguments are always supplied
  # draws a "default values … are never used" warning; drop the
  # defaults nobody relies on.
  defp strip_unused_defaults(items) do
    refs =
      for {:fun, fun} <- items, form <- fun.attrs ++ fun.clauses, ref <- local_refs(form) do
        ref
      end
      |> MapSet.new()

    Enum.map(items, fn
      {:fun, %{public?: false, key: {name, arity}, min_arity: min} = fun} when min < arity ->
        if Enum.any?(min..(arity - 1)//1, &MapSet.member?(refs, {name, &1})) do
          {:fun, fun}
        else
          {:fun, %{fun | clauses: Enum.map(fun.clauses, &strip_defaults/1)}}
        end

      item ->
        item
    end)
  end

  defp strip_defaults({kind, m, [head | rest]}) when kind in [:def, :defp] do
    head =
      Macro.prewalk(head, fn
        {:\\, _, [arg, _default]} -> arg
        node -> node
      end)

    {kind, m, [head | rest]}
  end

  defp strip_defaults(form), do: form

  defp literal({:__block__, _, [value]}), do: value
  defp literal(value), do: value

  # ---------------------------------------------------------------------
  # Rendering
  # ---------------------------------------------------------------------

  defp render_item({:type, _owner, ast}), do: render(ast)

  defp render_item({:fun, fun}) do
    (fun.attrs ++ fun.clauses) |> Enum.map_join("\n", &render/1)
  end

  defp render(ast) do
    ast
    |> Code.quoted_to_algebra(escape: false)
    |> Inspect.Algebra.format(98)
    |> IO.iodata_to_binary()
  end
end
