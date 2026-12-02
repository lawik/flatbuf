defmodule Flatbuf.Gen do
  @moduledoc """
  Shared helpers for the `flatbuf.gen`, `flatbuf.gen.check`, and
  `compile.flatbuf` Mix tasks.

  Resolves a list of `.fbs` paths into a flat list of
  `{module_atom, source_string, output_path}` artifacts so each task
  can do its own thing (write to disk, compare to disk, manifest).
  """

  alias Flatbuf.Codegen
  alias Flatbuf.Schema.Resolver

  @known_niceties [:behaviour, :jason]

  @type artifact :: %{module: module(), source: String.t(), path: Path.t()}

  @type plan_options :: [
          out: Path.t(),
          wire_module: module() | String.t(),
          namespace: String.t() | nil,
          include: [Path.t()],
          niceties: [atom()],
          json: boolean(),
          verify: boolean(),
          accessors: boolean(),
          moduledoc: boolean(),
          single_module: module() | String.t() | nil,
          roots: [String.t()],
          exclude: [String.t()]
        ]

  # Generation options shared verbatim by the CLI tasks, the Mix
  # compiler config, and `Flatbuf.generate_from_path/2`.
  @feature_flags [:json, :verify, :accessors, :moduledoc]

  @doc """
  `OptionParser` switches shared by `mix flatbuf.gen` and
  `mix flatbuf.gen.check`.
  """
  @spec cli_switches() :: keyword()
  def cli_switches() do
    [
      out: :string,
      wire_module: :string,
      namespace: :string,
      include: :keep,
      niceties: :string,
      json: :boolean,
      verify: :boolean,
      accessors: :boolean,
      moduledoc: :boolean,
      single_module: :string,
      root: :keep,
      exclude: :keep
    ]
  end

  @doc """
  Turn parsed CLI switches (see `cli_switches/0`) into `plan/2` options.
  Raises `ArgumentError` for an unknown nicety.
  """
  @spec cli_plan_opts(keyword()) :: plan_options()
  def cli_plan_opts(opts) do
    [
      out: Keyword.get(opts, :out, "lib"),
      wire_module: opts[:wire_module] || "Flatbuf.Generated.Wire",
      namespace: opts[:namespace],
      include: Keyword.get_values(opts, :include),
      niceties: parse_niceties(opts[:niceties]),
      single_module: opts[:single_module],
      roots: Keyword.get_values(opts, :root),
      exclude: Keyword.get_values(opts, :exclude)
    ] ++ Keyword.take(opts, @feature_flags)
  end

  @doc """
  Turn a `config :app, :flatbuf` keyword list into `plan/2` options.
  Raises `ArgumentError` for unknown niceties or a non-boolean flag.
  """
  @spec config_plan_opts(keyword()) :: plan_options()
  def config_plan_opts(config) do
    flags =
      for flag <- @feature_flags, Keyword.has_key?(config, flag) do
        case Keyword.fetch!(config, flag) do
          value when is_boolean(value) ->
            {flag, value}

          other ->
            raise ArgumentError, "#{inspect(flag)} must be true or false, got: #{inspect(other)}"
        end
      end

    [
      out: Keyword.get(config, :out, "lib"),
      wire_module: Keyword.get(config, :wire_module, "Flatbuf.Generated.Wire"),
      namespace: Keyword.get(config, :namespace),
      include: Keyword.get(config, :include, []),
      niceties: validate_niceties!(Keyword.get(config, :niceties, [])),
      single_module: Keyword.get(config, :single_module),
      roots: Keyword.get(config, :roots, []),
      exclude: Keyword.get(config, :exclude, [])
    ] ++ flags
  end

  @doc """
  The `Flatbuf.Codegen` options selected by a `plan/2` option list:
  string module names become atoms and unset keys take their defaults.
  """
  @spec codegen_opts(keyword()) :: Codegen.options()
  def codegen_opts(opts) do
    single =
      case opts[:single_module] do
        nil -> nil
        name -> parse_module_name(name)
      end

    roots =
      case Keyword.get(opts, :roots) || [] do
        [] -> nil
        list -> list
      end

    [
      wire_module: parse_module_name(opts[:wire_module] || "Flatbuf.Generated.Wire"),
      namespace: opts[:namespace],
      niceties: Keyword.get(opts, :niceties, []),
      single_module: single,
      roots: roots,
      exclude: Keyword.get(opts, :exclude) || []
    ] ++ Enum.map(@feature_flags, &{&1, Keyword.get(opts, &1, true)})
  end

  @doc """
  Resolve each schema path, generate artifacts for the entire set, and
  return a list keyed by absolute output path.

  A type reachable from several schemas is emitted once (the first
  schema to declare it wins). Returns `{:ok, [artifact]}`, the first
  resolver error, or a `t:Flatbuf.Codegen.error/0` when the options
  cannot be applied to the schemas (blamed on the first path).
  """
  @spec plan([Path.t()], plan_options()) ::
          {:ok, [artifact()]} | {:error, term()}
  def plan(paths, opts) when is_list(paths) do
    out_dir = Keyword.get(opts, :out, "lib")
    include_paths = Keyword.get(opts, :include, [])
    codegen_opts = codegen_opts(opts)

    with {:ok, schemas} <- resolve_all(paths, include_paths),
         :ok <- validate(schemas, codegen_opts, paths) do
      artifacts =
        schemas
        |> Codegen.generate_all(codegen_opts)
        |> Enum.map(fn {module, source} ->
          %{module: module, source: source, path: output_path(out_dir, module)}
        end)

      {:ok, artifacts}
    end
  end

  defp validate(schemas, codegen_opts, paths) do
    case Codegen.validate(schemas, codegen_opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {List.first(paths) || "", reason}}
    end
  end

  @doc """
  Convert a dotted module-name string (`"My.App"`) or already-atom into
  a module atom. Idempotent.
  """
  @spec parse_module_name(module() | String.t()) :: module()
  def parse_module_name(name) when is_atom(name), do: name

  def parse_module_name(name) when is_binary(name) do
    name |> String.split(".") |> Module.concat()
  end

  @doc """
  The niceties the code generator knows about.
  """
  @spec known_niceties() :: [atom()]
  def known_niceties(), do: @known_niceties

  @doc """
  Parse a comma-separated nicety list (`"behaviour,jason"`) into a list
  of atoms. `nil` returns `[]` so this can be used directly on
  `OptionParser` output.

  Raises `ArgumentError` for names outside `known_niceties/0`, so a
  typo (`--niceties behavior`) fails loudly instead of silently doing
  nothing.
  """
  @spec parse_niceties(nil | String.t()) :: [atom()]
  def parse_niceties(nil), do: []

  def parse_niceties(str) when is_binary(str) do
    str
    |> String.split(",", trim: true)
    |> Enum.map(&parse_nicety!(String.trim(&1)))
  end

  defp parse_nicety!(name) do
    Enum.find(@known_niceties, &(Atom.to_string(&1) == name)) ||
      raise ArgumentError,
            "unknown nicety #{inspect(name)}; valid niceties: #{known_niceties_string()}"
  end

  @doc """
  Validate a list of nicety atoms (the `niceties:` config form used by
  `compile.flatbuf`). Returns the list unchanged, or raises
  `ArgumentError` naming the unknown entries and the valid set.
  """
  @spec validate_niceties!([atom()]) :: [atom()]
  def validate_niceties!(niceties) when is_list(niceties) do
    case Enum.reject(niceties, &(&1 in @known_niceties)) do
      [] ->
        niceties

      unknown ->
        raise ArgumentError,
              "unknown niceties #{inspect(unknown)}; valid niceties: #{known_niceties_string()}"
    end
  end

  defp known_niceties_string() do
    Enum.map_join(@known_niceties, ", ", &Atom.to_string/1)
  end

  @doc """
  Render a resolver/parser/lexer error term — the `reason` half of the
  `{:error, {file, reason}}` returned by `plan/2` — as a friendly
  one-line message.

  The most common user mistakes (an unknown type, a missing include, an
  unreadable file) get tailored text; anything else is inspected, with a
  trailing source line surfaced when the tuple carries one.
  """
  @spec format_error(term()) :: String.t()
  def format_error({:unknown_type, name, line}),
    do: "unknown type #{inspect(name)}#{at_line(line)}"

  def format_error({:include_not_found, rel, includer, searched}) do
    "could not find included file #{inspect(rel)} (included from #{includer}); searched:\n" <>
      Enum.map_join(searched, "\n", &("  " <> &1))
  end

  def format_error({:cannot_read, path, reason}),
    do: "cannot read #{path}: #{:file.format_error(reason)}"

  def format_error({tag, _, _} = reason) when tag == :name_collision,
    do: Codegen.format_error(reason)

  def format_error({tag, _} = reason)
      when tag in [:unknown_root, :unknown_exclude, :invalid_option],
      do: Codegen.format_error(reason)

  def format_error(reason) when is_tuple(reason) and tuple_size(reason) >= 2 do
    list = Tuple.to_list(reason)
    last = List.last(list)

    if is_integer(last) and last > 0 and last < 100_000 do
      front = list |> Enum.drop(-1) |> List.to_tuple()
      "#{inspect(front)}#{at_line(last)}"
    else
      inspect(reason)
    end
  end

  def format_error(reason), do: inspect(reason)

  defp at_line(nil), do: ""
  defp at_line(line) when is_integer(line), do: " (line #{line})"

  @doc """
  Translate a module atom to its on-disk path under `out_dir`, mirroring
  Elixir's standard `Macro.underscore`-per-segment layout.
  """
  @spec output_path(Path.t(), module()) :: Path.t()
  def output_path(out_dir, module) do
    relative =
      module
      |> Module.split()
      |> Enum.map(&Macro.underscore/1)
      |> Path.join()
      |> Kernel.<>(".ex")

    Path.join(out_dir, relative)
  end

  defp resolve_all(paths, include_paths) do
    Enum.reduce_while(paths, {:ok, []}, fn p, {:ok, acc} ->
      case Resolver.resolve_path(p, include_paths: include_paths) do
        {:ok, schema} ->
          {:cont, {:ok, [schema | acc]}}

        # The resolver tags errors with the file they occurred in;
        # unwrap so consumers blame the failing include, not the
        # top-level schema that pulled it in.
        {:error, {:in_file, file, reason}} ->
          {:halt, {:error, {file, reason}}}

        {:error, reason} ->
          {:halt, {:error, {p, reason}}}
      end
    end)
    |> case do
      {:ok, schemas} -> {:ok, Enum.reverse(schemas)}
      err -> err
    end
  end
end
