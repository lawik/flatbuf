# Changelog

## v0.2.0 — 2026-12-02

Regenerate your schemas after upgrading: the fixes below live in the
generated code.

### Security

- **Decode and verify are now bounded by buffer size.** A buffer may
  legally point at one subtree many times; nested a few levels deep, a
  ~1 KB buffer described 2^N tables and `decode/1` / `verify/1` would
  walk all of them (seconds of CPU and hundreds of MB from a 2.8 KB
  input). `:max_depth` bounded depth, not fan-out, so it did not help.
  Both now charge every table (4 bytes) and vector element (its size)
  against a `:budget` that defaults to the buffer's byte size (at
  least 1024) — a buffer that shares nothing can never exceed it — and
  stop with `{:error, :budget_exceeded}` (decode) or
  `{:error, :budget_exceeded, path}` (verify). Pass `budget: n` or
  `budget: :infinity` to raise it.
- `decode/2` now enforces `:max_depth` (default 64) as well, returning
  `{:error, :depth_exceeded}`; previously only the verifier did.
- A vector whose claimed length runs far past the buffer is rejected
  before any element is read.

### Added

- `decode/2`, `decode_size_prefixed/2` and `decode_at/3` take
  `:max_depth` / `:budget`; `verify/2` and `verify_size_prefixed/2`
  take `:budget` next to `:max_depth`. Invalid values raise
  `ArgumentError`.
- Generation flags to trim the output, for `mix flatbuf.gen`,
  `mix flatbuf.gen.check`, the `:flatbuf` compiler config and
  `Flatbuf.generate_from_path/2`: `--no-json` (`json: false`),
  `--no-verify` (`verify: false`), `--no-accessors`
  (`accessors: false`) and `--no-moduledoc` (`moduledoc: false`, i.e.
  `@moduledoc false` on every generated module).
- The Wire module only contains what the generated code uses: no FNV
  hash helpers unless a field has the `(hash: ...)` attribute, no
  binary search unless a keyed vector exists, no verifier primitives
  under `--no-verify`.
- **Single-module output** (`--single-module NAME`,
  `single_module: "NAME"`): one module with per-type function names
  (`decode_message/1`, `encode_footer/1`, `metadata_version_value/1`,
  …), tables and structs as plain maps with `<type>_t()` typespecs,
  wire helpers folded in as private functions, and unreachable private
  functions dropped. `--root TABLE` (`roots: [...]`) limits the public
  entry points and removes everything they cannot reach. Behaviour is
  identical to the multi-module output, which it is derived from.
- `Flatbuf.Codegen.generate_all/2` generates several schemas as one
  unit; `Flatbuf.Codegen.validate/2` reports naming problems up front.

### Changed

- Two schema types that would be generated under the same Elixir name
  — same short name in different namespaces with `--namespace` or
  `--single-module` — are now an error naming both types. Previously
  the second one was silently dropped.
- With several schemas in one run, the Wire module is sized for all of
  them rather than for the first.
- The verifier checks vectors of scalars, enums and structs in one
  bounds check instead of once per element (same verdicts, less work).
- Internal generated functions changed arity (`decode_at/4`,
  `__verify_at__/4`, union `decode_variant/5`,
  `__verify_variant__/5`). The documented API is unchanged; code that
  called the `@doc false` functions directly needs updating.
- `Flatbuf.Table`: `decode/2` added, `verify/1,2` now optional
  callbacks (absent under `--no-verify`).
- Generated `from_json/1` no longer trips the Elixir 1.20 type
  checker ("comparison between distinct types"); generated code
  compiles warning-free on 1.18 – 1.20 under every flag combination.

### Housekeeping

- CI also runs on Elixir 1.20 / OTP 29.
- Dependencies updated; the unused direct `:igniter` dev dependency is
  gone, and with it the `mint`/`req` chain that `mix hex.audit` flagged.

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
