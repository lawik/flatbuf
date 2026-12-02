# The upstream google/flatbuffers corpus (and the flatc oracle binary)
# are fetched on demand and gitignored. Without them the suite still
# runs — the corpus-gated modules skip themselves — but say so once up
# front instead of leaving a pile of unexplained skips.
unless File.exists?(Path.expand("fixtures/upstream", __DIR__)) do
  IO.puts("""
  flatbuf: upstream corpus not present — running the offline subset \
  (corpus-gated tests are skipped).
  flatbuf: for the full suite, run:
      MIX_ENV=test mix flatbuf.fetch_fixtures
      MIX_ENV=test mix flatbuf.fetch_flatc
  """)
end

# CI's full job sets FLATBUF_REQUIRE_ORACLE=1: there the corpus and
# flatc are fetched first, so a missing one means the fetch quietly
# did nothing — and every differential suite would skip itself and
# leave the job green. Fail loudly instead.
if System.get_env("FLATBUF_REQUIRE_ORACLE") in ["1", "true"] do
  missing =
    [
      {"the upstream corpus (mix flatbuf.fetch_fixtures)", Flatbuf.Test.Upstream.available?()},
      {"flatc (mix flatbuf.fetch_flatc)", Flatbuf.Test.Flatc.available?()}
    ]
    |> Enum.reject(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))

  if missing != [] do
    IO.puts(
      :stderr,
      "flatbuf: FLATBUF_REQUIRE_ORACLE is set but missing: " <> Enum.join(missing, ", ")
    )

    System.halt(1)
  end

  IO.puts("flatbuf: oracle present — #{Flatbuf.Test.Flatc.version()}")
end

# Tests tagged `:dialyzer` run dialyzer over generated code (see
# `Flatbuf.Test.Dialyzer`). They need the `:dialyzer` OTP application,
# which some OTP packagings ship separately.
exclude =
  if Flatbuf.Test.Dialyzer.available?() do
    []
  else
    IO.puts("flatbuf: the :dialyzer application is not available — skipping :dialyzer tests.")
    [:dialyzer]
  end

ExUnit.start(exclude: exclude)
