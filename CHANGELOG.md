# Changelog

## v0.1.0 — 2026-06-10

Initial release (extracted from `sprawl/arrow`).

- Schema front-end: lexer, parser, and resolver for `.fbs` files with
  recursive `include` handling (a file's includes load before its own
  declarations, as in `flatc`), namespace threading, and validation
  mirroring `flatc` semantics — duplicate field/variant/type names,
  explicit `(id: N)` rules, default-value typing and range checks,
  enum value ranges (incl. `bit_flags` shifts), `force_align`
  power-of-two/bounds checks, union variant cap, struct restrictions.
  Errors carry the offending name, source line, and file.
- Codegen for tables, structs, enums (incl. `bit_flags`), and unions
  (incl. vectors of unions and union underlying types) into plain
  `.ex` files with no runtime dependency on `:flatbuf`. Emitted
  sources are formatted, so they pass `mix format --check-formatted`
  as-is.
- Generated root tables expose `encode/1`, `decode/1`, `verify/1,2`,
  `to_json/1`, `from_json/1`, `build/2` for nested-buffer assembly,
  `decode_at/2`, size-prefixed variants
  (`encode_size_prefixed/1` and friends), per-field accessors, and
  `file_identifier/0` / `file_extension/0` when the schema declares
  them.
- Encode-path validation: `encode/1` never raises on a bad input map.
  Out-of-range or wrong-typed scalars return
  `{:error, {:scalar_out_of_range | :invalid_scalar, field, kind,
  value}}` instead of silently truncating; `(required)` fields fail
  with `{:error, {:flatbuf_required, name}}` when missing; an unknown
  enum/`bit_flags`/union variant or other structural mistake comes back
  as `{:error, {:invalid_input, exception}}` (a typo'd `bit_flags`
  atom errors rather than silently encoding nothing).
- Verifier for untrusted buffers: bounds-checks vtables, inline
  fields, vectors (incl. parallel union vectors), and strings;
  errors are `{:error, reason, path}` with a root-first path locating
  the failure; recursion depth bounded via `max_depth:` (default 64).
  `verify_size_prefixed/2` ignores bytes past the declared size, the
  same as `decode_size_prefixed/1`, so a buffer read from a shared
  stream verifies.
- Optional scalars (`= null`) distinguish absence from explicit
  defaults on the wire; deprecated fields are skipped on encode but
  still surfaced on decode; key-sorted vectors with binary-search
  lookup; shared strings; `force_align`; nested flatbuffers; FNV-32/64
  `(hash: ...)` attributes.
- Mix tooling: `mix flatbuf.gen` (file-emitting codegen with
  namespace/include/wire-module overrides), `mix flatbuf.gen.check`
  (CI gate that fails when committed output is stale), and a
  `:flatbuf` Mix compiler that regenerates configured schemas on
  every `mix compile` with manifest-gated writes and stale-output
  cleanup. `--niceties behaviour,jason` opt into
  `@behaviour Flatbuf.Table` / `@derive Jason.Encoder`; the default
  output is dependency-free.
- Mix-task errors render through `Flatbuf.Gen.format_error/1` (an
  unknown type names the type and source line; a missing include lists
  the searched paths) rather than inspecting raw internal tuples.
- Requires Elixir ~> 1.18 (generated code uses the built-in `JSON`
  module); CI exercises the suite on both 1.18 and 1.19.
- Differentially tested against the upstream `flatc` test corpus in
  both directions (decode the corpus, verify our encodings with
  `flatc`), plus property-based round-trip tests derived from the
  schema IR.
