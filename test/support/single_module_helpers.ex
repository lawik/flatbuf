defmodule Flatbuf.Test.SingleModule do
  @moduledoc """
  Helpers for exercising the single-module output next to the
  multi-module output of the same schema.
  """

  @doc """
  The public single-module function name for `fun` of the table (or
  enum) whose short name is `short` — `fun(:decode, "RecordBatch")`
  is `:decode_record_batch`.
  """
  def fun(fun, short) when is_atom(fun) and is_binary(short) do
    :"#{fun}_#{Macro.underscore(short)}"
  end

  @doc """
  Recursively turn structs into bare maps — the shape the
  single-module decoder returns for the same buffer.
  """
  def plain(%_{} = struct), do: struct |> Map.from_struct() |> plain()
  def plain(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, plain(v)} end)
  def plain(list) when is_list(list), do: Enum.map(list, &plain/1)

  def plain(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> plain() |> List.to_tuple()

  def plain(other), do: other

  @doc "True if `term` contains a struct anywhere."
  def has_struct?(%_{}), do: true
  def has_struct?(map) when is_map(map), do: Enum.any?(map, fn {_k, v} -> has_struct?(v) end)
  def has_struct?(list) when is_list(list), do: Enum.any?(list, &has_struct?/1)
  def has_struct?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> has_struct?()
  def has_struct?(_), do: false

  @doc """
  Reduce a decode/encode/verify result to what must be identical
  across the two outputs: exceptions carried in error tuples mention
  module and function names, so only their type is kept.
  """
  # A malformed buffer fails a bounds-checked read in both outputs, but
  # not the same kind of read: the multi-module readers slice with
  # `binary_part/3` (`ArgumentError`), the single module's match on
  # the buffer (`MatchError`). Which exception is carried is not part
  # of the contract; that the buffer is rejected as malformed is.
  def comparable({:error, {:malformed_buffer, exception}}) when is_exception(exception),
    do: {:error, :malformed_buffer}

  def comparable({:error, {tag, %_{} = exception}}) when is_exception(exception),
    do: {:error, {tag, exception.__struct__}}

  def comparable({:ok, value}), do: {:ok, plain(value)}
  def comparable(other), do: other

  @doc """
  Run `fun`, mapping a raise to `{:raised, exception_module}` so two
  implementations can be compared even where they (both) raise.
  """
  def capture(fun) do
    comparable(fun.())
  rescue
    e -> {:raised, e.__struct__}
  end

  @doc """
  Write `artifacts` under a fresh temp directory and compile them the
  way `mix compile` would. Returns the warning diagnostics (empty when
  the generated code is clean under `--warnings-as-errors`). The
  compiled modules are purged again.
  """
  def compile_warnings(artifacts) do
    dir = Path.join(System.tmp_dir!(), "flatbuf_gen_#{System.unique_integer([:positive])}")

    files =
      for {module, source} <- artifacts do
        path = Flatbuf.Gen.output_path(Path.join(dir, "lib"), module)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, source)
        path
      end

    ebin = Path.join(dir, "ebin")
    File.mkdir_p!(ebin)

    try do
      case Kernel.ParallelCompiler.compile_to_path(files, ebin, return_diagnostics: true) do
        {:ok, modules, %{compile_warnings: compile, runtime_warnings: runtime}} ->
          for mod <- modules do
            :code.purge(mod)
            :code.delete(mod)
          end

          Enum.map(compile ++ runtime, & &1.message)

        {:error, errors, _warnings} ->
          raise "generated code failed to compile: " <>
                  Enum.map_join(errors, "\n", & &1.message)
      end
    after
      File.rm_rf!(dir)
    end
  end
end
