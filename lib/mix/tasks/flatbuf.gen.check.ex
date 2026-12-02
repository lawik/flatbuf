defmodule Mix.Tasks.Flatbuf.Gen.Check do
  @shortdoc "CI gate: fail if regenerating flatbuf schemas would change anything"

  @moduledoc """
  Re-run the `flatbuf.gen` pipeline and compare its output to the files
  currently on disk. Exits 0 if every emitted artifact already matches
  the committed source, non-zero otherwise. Nothing is written.

      mix flatbuf.gen.check SCHEMA.fbs [...] [--out PATH] [--namespace NAME]
                                          [--wire-module NAME] [--include PATH]
                                          [--niceties LIST]
                                          [--no-json] [--no-verify] [--no-accessors]
                                          [--no-moduledoc]
                                          [--single-module NAME [--root TABLE ...]
                                                                [--exclude TABLE ...]]

  Designed for CI: drop it after the tests step, and a forgotten
  regenerate-after-schema-edit gets caught before merge.

  Flags mirror `mix flatbuf.gen` (no `--force`; this task never writes)
  and must be the ones the committed files were generated with — the
  output depends on them, so a different set reports drift.
  """

  use Mix.Task

  alias Flatbuf.Gen

  @impl Mix.Task
  def run(argv) do
    {opts, paths} = OptionParser.parse!(argv, strict: Gen.cli_switches())

    if paths == [] do
      Mix.raise("flatbuf.gen.check: no schema files given")
    end

    plan_opts = plan_opts!(opts)

    case Gen.plan(paths, plan_opts) do
      {:ok, artifacts} ->
        drifts = Enum.flat_map(artifacts, &diff_artifact/1)

        if drifts == [] do
          Mix.shell().info("flatbuf.gen.check: #{length(artifacts)} artifacts match")
          :ok
        else
          for {tag, path} <- drifts do
            Mix.shell().error("#{tag} #{Path.relative_to_cwd(path)}")
          end

          Mix.raise(
            "flatbuf.gen.check: #{length(drifts)} drift(s); run `mix flatbuf.gen` and commit the result"
          )
        end

      {:error, {path, reason}} ->
        Mix.raise("flatbuf.gen.check: #{Path.relative_to_cwd(path)}: #{Gen.format_error(reason)}")
    end
  end

  defp diff_artifact(%{path: path, source: source}) do
    cond do
      !File.exists?(path) -> [{"missing  ", path}]
      File.read!(path) != source -> [{"differs  ", path}]
      true -> []
    end
  end

  defp plan_opts!(opts) do
    Gen.cli_plan_opts(opts)
  rescue
    e in ArgumentError -> Mix.raise("flatbuf.gen.check: " <> Exception.message(e))
  end
end
