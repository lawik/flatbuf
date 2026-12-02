defmodule Flatbuf do
  @moduledoc """
  `flatbuf` — pure-Elixir FlatBuffers with compile-time, file-emitting
  code generation.

  The user-facing entry points are the Mix tasks (`mix flatbuf.gen`) and
  the resolver/codegen modules:

  * `Flatbuf.Schema.Parser` — `.fbs` source → CST.
  * `Flatbuf.Schema.Resolver` — CST → resolved `%Flatbuf.Schema{}`.
  * `Flatbuf.Codegen` — schema → list of `{module, source}` artifacts.

  Generated code is dependency-free: a project can `mix flatbuf.gen` and
  drop `:flatbuf` from `deps` without breaking anything.
  """

  @doc """
  Convenience: parse, resolve, and generate from a schema file.

  Returns the list of `{module_name, source_string}` artifacts the way
  `Flatbuf.Codegen.generate/2` does. Useful for scripts and tests; the
  Mix task is the supported workflow.

  Options:

    * `:wire_module` — name of the emitted wire helper module
      (default `Flatbuf.Generated.Wire`).
    * `:namespace` — root-namespace override (see `Flatbuf.Codegen`).
    * `:niceties` — list of nicety atoms (`:behaviour`, `:jason`).
    * `:include` — extra directories to search for `include` files.
    * `:json`, `:verify`, `:accessors`, `:moduledoc` — booleans
      (default `true`) that trim the generated code; see
      `Flatbuf.Codegen.generate_all/2`.
    * `:single_module` — module name (atom or string) selecting the
      single-module, map-based output.
    * `:roots` — with `:single_module`, the tables to expose as entry
      points.
    * `:exclude` — with `:single_module`, the tables to leave out.

  Returns `{:error, reason}` for resolver errors and for option /
  naming problems (`t:Flatbuf.Codegen.error/0`).
  """
  alias Flatbuf.Codegen
  alias Flatbuf.Gen
  alias Flatbuf.Schema.Resolver

  @spec generate_from_path(Path.t(), keyword()) ::
          {:ok, [{module(), String.t()}]} | {:error, term()}
  def generate_from_path(path, opts \\ []) do
    resolve_opts = [include_paths: Keyword.get(opts, :include, [])]
    codegen_opts = Gen.codegen_opts(opts)

    with {:ok, schema} <- Resolver.resolve_path(path, resolve_opts),
         :ok <- Codegen.validate([schema], codegen_opts) do
      {:ok, Codegen.generate_all([schema], codegen_opts)}
    end
  end
end
