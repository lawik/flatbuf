defmodule Flatbuf.Test.Dialyzer do
  @moduledoc """
  Runs dialyzer over generated code from inside the test suite.

  Consumers commit the generated modules and run dialyzer over their
  whole project, so "dialyzer-clean" is part of what the generator
  promises — a clause the schema can never reach is a warning in
  *their* build. The tests tagged `:dialyzer` pin that.

  The PLT (erts, kernel, stdlib, elixir) is built once per
  OTP/Elixir pair under the build directory — about half a minute —
  and reused afterwards; `mix test --exclude dialyzer` skips these
  tests altogether. When the `:dialyzer` application is not installed
  the tag is excluded up front (see `test/test_helper.exs`).
  """

  @apps [:erts, :kernel, :stdlib, :elixir]

  @doc "True if the `:dialyzer` OTP application can be loaded."
  def available? do
    Mix.ensure_application!(:dialyzer)
    Code.ensure_loaded?(:dialyzer)
  rescue
    _ -> false
  end

  @doc """
  Compile `artifacts` (`{module, source}` pairs) to a scratch directory
  and return dialyzer's warnings for them, formatted, with the default
  warning set — what `mix dialyzer` reports in a consumer project.
  """
  def warnings(artifacts) do
    dir = Path.join(System.tmp_dir!(), "flatbuf_dialyzer_#{System.unique_integer([:positive])}")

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
      {:ok, modules, _warnings} = compile_with_debug_info(files, ebin)

      for mod <- modules do
        :code.purge(mod)
        :code.delete(mod)
      end

      beams = for mod <- modules, do: String.to_charlist(Path.join(ebin, "#{mod}.beam"))

      [files: beams, from: :byte_code, plts: [String.to_charlist(plt!())], check_plt: false]
      |> :dialyzer.run()
      |> Enum.map(&(&1 |> :dialyzer.format_warning() |> List.to_string()))
    after
      File.rm_rf!(dir)
    end
  end

  # Dialyzer reads the abstract code from the beam files, which the
  # test environment may be compiling without. The compiler option is
  # global, so flip it under a lock and put it back; a module some
  # other test compiles meanwhile merely gains a debug chunk.
  defp compile_with_debug_info(files, ebin) do
    :global.trans({{__MODULE__, :compile}, self()}, fn ->
      previous = Code.get_compiler_option(:debug_info)
      Code.put_compiler_option(:debug_info, true)

      try do
        Kernel.ParallelCompiler.compile_to_path(files, ebin, return_diagnostics: true)
      after
        Code.put_compiler_option(:debug_info, previous)
      end
    end)
  end

  # Path of the PLT, building it first if this OTP/Elixir pair has none
  # yet. Serialized: several test modules may ask at once.
  defp plt! do
    :global.trans({{__MODULE__, :plt}, self()}, fn ->
      path =
        Path.join(
          Mix.Project.build_path(),
          "flatbuf_generated-otp#{:erlang.system_info(:otp_release)}" <>
            "-erts#{:erlang.system_info(:version)}-elixir#{System.version()}.plt"
        )

      if not File.exists?(path) do
        IO.puts("flatbuf: building the dialyzer PLT for generated-code tests (once): #{path}")
        dirs = for app <- @apps, do: app |> :code.lib_dir() |> Path.join("ebin") |> to_charlist()
        tmp = path <> ".tmp#{System.unique_integer([:positive])}"

        :dialyzer.run(
          analysis_type: :plt_build,
          files_rec: dirs,
          output_plt: String.to_charlist(tmp)
        )

        File.rename!(tmp, path)
      end

      path
    end)
  end
end
