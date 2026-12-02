defmodule Flatbuf.Codegen.Wire do
  @moduledoc """
  Emits the `<Root>.Flatbuf.Wire` helper module.

  The emitted module is the only piece of code the generated readers/writers
  depend on at runtime. It is itself dependency-free Elixir source. The
  template here changes only when the wire format changes; the user re-runs
  `mix flatbuf.gen` and the file gets refreshed alongside their typed
  modules.
  """

  @template ~S'''
  defmodule <%= MODULE %> do
    <%= MODULEDOC %>

    # ---------------------------------------------------------------------
    # Readers
    # ---------------------------------------------------------------------

    @compile {:inline,
              read_u8: 2,
              read_i8: 2,
              read_u16: 2,
              read_i16: 2,
              read_u32: 2,
              read_i32: 2,
              read_u64: 2,
              read_i64: 2,
              read_f32: 2,
              read_f64: 2,
              read_bool: 2,
              follow_uoffset: 2}

    def read_u8(buf, off), do: :binary.at(buf, off)

    def read_i8(buf, off) do
      <<v::signed-8>> = binary_part(buf, off, 1)
      v
    end

    def read_u16(buf, off) do
      <<v::little-16>> = binary_part(buf, off, 2)
      v
    end

    def read_i16(buf, off) do
      <<v::little-signed-16>> = binary_part(buf, off, 2)
      v
    end

    def read_u32(buf, off) do
      <<v::little-32>> = binary_part(buf, off, 4)
      v
    end

    def read_i32(buf, off) do
      <<v::little-signed-32>> = binary_part(buf, off, 4)
      v
    end

    def read_u64(buf, off) do
      <<v::little-64>> = binary_part(buf, off, 8)
      v
    end

    def read_i64(buf, off) do
      <<v::little-signed-64>> = binary_part(buf, off, 8)
      v
    end

    # NaN / Infinity have no Elixir-float representation that a
    # `<<v::float-32>>` pattern can bind, so we sniff the raw bits
    # before matching and return the corresponding atoms.
    def read_f32(buf, off) do
      <<raw::little-32>> = binary_part(buf, off, 4)
      f32_from_bits(raw)
    end

    def read_f64(buf, off) do
      <<raw::little-64>> = binary_part(buf, off, 8)
      f64_from_bits(raw)
    end

    defp f32_from_bits(0x7F800000), do: :infinity
    defp f32_from_bits(0xFF800000), do: :neg_infinity

    defp f32_from_bits(raw) do
      # Any other exponent=255 pattern is a NaN.
      if Bitwise.band(raw, 0x7F800000) == 0x7F800000 and Bitwise.band(raw, 0x007FFFFF) != 0 do
        :nan
      else
        <<v::little-float-32>> = <<raw::little-32>>
        v
      end
    end

    defp f64_from_bits(0x7FF0000000000000), do: :infinity
    defp f64_from_bits(0xFFF0000000000000), do: :neg_infinity

    defp f64_from_bits(raw) do
      exp_mask = 0x7FF0000000000000
      mantissa_mask = 0x000FFFFFFFFFFFFF

      if Bitwise.band(raw, exp_mask) == exp_mask and Bitwise.band(raw, mantissa_mask) != 0 do
        :nan
      else
        <<v::little-float-64>> = <<raw::little-64>>
        v
      end
    end

    def read_bool(buf, off), do: read_u8(buf, off) != 0

    @doc "Read a uoffset_t at `off` and return the absolute target position."
    def follow_uoffset(buf, off), do: off + read_u32(buf, off)

    @doc "Root table position: follow the uoffset at buffer position 0."
    def root_table_pos(buf), do: follow_uoffset(buf, 0)

    @doc """
    Return the offset (within the table) of `slot`, or 0 if the slot is
    absent or beyond the vtable's known size.
    """
    def read_vtable_field(buf, table_pos, slot) do
      soffset = read_i32(buf, table_pos)
      vt_pos = table_pos - soffset
      vt_size = read_u16(buf, vt_pos)

      if slot >= vt_size do
        0
      else
        read_u16(buf, vt_pos + slot)
      end
    end

    @doc "Read a length-prefixed string at `pos` (the position of the u32 length)."
    def read_string_at(buf, pos) do
      len = read_u32(buf, pos)
      binary_part(buf, pos + 4, len)
    end

    @doc "Read the element count of a vector at `pos` (the position of the u32 count)."
    def read_vector_count(buf, pos), do: read_u32(buf, pos)

    @doc "Return the absolute position of element `i` in a vector at `pos`."
    def vector_elem_pos(pos, i, elem_size), do: pos + 4 + i * elem_size

    #@@section limits
    # ---------------------------------------------------------------------
    # Decode / verify limits
    #
    # FlatBuffers offsets only point forward, so a buffer can never
    # contain a cycle — but it can legally point at one subtree many
    # times. Nest that a few levels deep and a tiny buffer describes an
    # exponentially large tree. Every generated decoder and verifier
    # therefore carries a nesting depth and a shared visit budget (an
    # `:atomics` counter, so the decoder's return values stay plain
    # terms) and stops cleanly once either runs out.
    #
    # The budget is counted in bytes of buffer visited: 4 per table
    # (its soffset — the least a table occupies) and the element size
    # per vector element. Visiting every part of a buffer once can
    # therefore never cost more than the buffer's size, which is the
    # default budget; only repeated visits to shared data exceed it.
    # ---------------------------------------------------------------------

    @doc """
    Resolve the `:max_depth` / `:budget` options for `buf` into
    `{max_depth, budget}`, where `budget` is the counter the generated
    readers charge. The budget defaults to the buffer's byte size (at
    least 1024).
    """
    def limits(buf, opts) do
      max_depth =
        case Keyword.get(opts, :max_depth, 64) do
          n when is_integer(n) and n >= 0 ->
            n

          other ->
            raise ArgumentError,
                  ":max_depth must be a non-negative integer, got: " <> inspect(other)
        end

      initial =
        case Keyword.get(opts, :budget) do
          nil ->
            max(byte_size(buf), 1024)

          :infinity ->
            0x7FFFFFFFFFFFFFFF

          n when is_integer(n) and n >= 0 ->
            min(n, 0x7FFFFFFFFFFFFFFF)

          other ->
            raise ArgumentError,
                  ":budget must be a non-negative integer or :infinity, got: " <> inspect(other)
        end

      budget = :atomics.new(1, signed: true)
      :atomics.put(budget, 1, initial)
      {max_depth, budget}
    end

    @doc """
    Run `fun.(max_depth, budget)` with limits resolved from `opts`,
    raising `ArgumentError` if the decode exceeds one. Backs the
    position-level readers (`decode_at/3`, field accessors), which
    return bare values rather than result tuples.
    """
    def with_limits(buf, opts, fun) when is_function(fun, 2) do
      {max_depth, budget} = limits(buf, opts)

      try do
        fun.(max_depth, budget)
      catch
        {:flatbuf_limit, reason} ->
          raise ArgumentError, "flatbuf decode limit exceeded: " <> Atom.to_string(reason)
      end
    end

    @doc """
    Account for entering one table during decode. Throws
    `{:flatbuf_limit, :depth_exceeded}` or
    `{:flatbuf_limit, :budget_exceeded}`; the generated `decode/2`
    turns either into an `{:error, reason}` tuple.
    """
    def charge_table(depth, budget) do
      if depth <= 0, do: throw({:flatbuf_limit, :depth_exceeded})
      charge(budget, 4)
    end

    @doc "Charge `n` bytes (vector elements) against the decode budget."
    def charge(budget, n) do
      if :atomics.sub_get(budget, 1, n) < 0 do
        throw({:flatbuf_limit, :budget_exceeded})
      end

      :ok
    end

    #@@section hash
    # ---------------------------------------------------------------------
    # `(hash: "…")` attribute support
    #
    # An int/long field tagged with this attribute stores a hash of a
    # string. On encode, users can pass either the already-computed
    # integer or the source string; `maybe_hash/2` dispatches.
    # ---------------------------------------------------------------------

    @doc """
    Hash binaries with `alg`; anything else passes through (an
    already-hashed integer, `nil`, or a wrong-typed value for the
    scalar check that follows to reject).
    """
    def maybe_hash(value, alg) do
      if is_binary(value), do: hash(value, alg), else: value
    end

    defp hash(s, :fnv1_32), do: fnv1_32(s)
    defp hash(s, :fnv1a_32), do: fnv1a_32(s)
    defp hash(s, :fnv1_64), do: fnv1_64(s)
    defp hash(s, :fnv1a_64), do: fnv1a_64(s)

    @doc "FNV-1 32-bit hash."
    def fnv1_32(s) when is_binary(s) do
      fnv1_loop(s, 0x811C9DC5, 0x01000193, 0xFFFFFFFF)
    end

    @doc "FNV-1a 32-bit hash."
    def fnv1a_32(s) when is_binary(s) do
      fnv1a_loop(s, 0x811C9DC5, 0x01000193, 0xFFFFFFFF)
    end

    @doc "FNV-1 64-bit hash."
    def fnv1_64(s) when is_binary(s) do
      fnv1_loop(s, 0xCBF29CE484222325, 0x00000100000001B3, 0xFFFFFFFFFFFFFFFF)
    end

    @doc "FNV-1a 64-bit hash."
    def fnv1a_64(s) when is_binary(s) do
      fnv1a_loop(s, 0xCBF29CE484222325, 0x00000100000001B3, 0xFFFFFFFFFFFFFFFF)
    end

    defp fnv1_loop(<<>>, acc, _prime, _mask), do: acc

    defp fnv1_loop(<<b, rest::binary>>, acc, prime, mask) do
      acc = Bitwise.band(acc * prime, mask) |> Bitwise.bxor(b)
      fnv1_loop(rest, acc, prime, mask)
    end

    defp fnv1a_loop(<<>>, acc, _prime, _mask), do: acc

    defp fnv1a_loop(<<b, rest::binary>>, acc, prime, mask) do
      acc = Bitwise.band(Bitwise.bxor(acc, b) * prime, mask)
      fnv1a_loop(rest, acc, prime, mask)
    end

    #@@section search
    @doc """
    Binary-search a vector of `uoffset_t` (`[Table]`) by `target` key.

    `key_fn` is `(buf, table_pos -> key_value)` — typically the
    `__key_at__/2` getter the table generator emits for its `(key)`
    field. Returns the matching table's absolute position, or `nil`.

    Assumes the vector is already sorted ascending by key (the
    FlatBuffers convention for `(key)`-marked fields).
    """
    def binary_search_offset_vector(buf, vec_pos, count, target, key_fn)
        when is_function(key_fn, 2) do
      do_binary_search(buf, vec_pos, 0, count - 1, target, key_fn)
    end

    defp do_binary_search(_buf, _vec_pos, lo, hi, _target, _key_fn) when lo > hi, do: nil

    defp do_binary_search(buf, vec_pos, lo, hi, target, key_fn) do
      mid = div(lo + hi, 2)
      elem_pos = vector_elem_pos(vec_pos, mid, 4)
      table_pos = follow_uoffset(buf, elem_pos)
      key = key_fn.(buf, table_pos)

      cond do
        key == target -> table_pos
        compare_keys(key, target) < 0 -> do_binary_search(buf, vec_pos, mid + 1, hi, target, key_fn)
        true -> do_binary_search(buf, vec_pos, lo, mid - 1, target, key_fn)
      end
    end

    # Three-way compare for arbitrary keys (numbers, strings, atoms).
    # Returns negative / 0 / positive Erlang-style.
    defp compare_keys(a, b) when is_binary(a) and is_binary(b) do
      cond do
        a < b -> -1
        a > b -> 1
        true -> 0
      end
    end

    defp compare_keys(a, b) when is_number(a) and is_number(b), do: a - b
    defp compare_keys(a, b), do: if(a < b, do: -1, else: if(a > b, do: 1, else: 0))

    #@@section core
    # ---------------------------------------------------------------------
    # Encode-side scalar validation — generated `build/2` code routes
    # every scalar headed for the wire through these. Elixir binary
    # construction truncates out-of-range integers silently, so without
    # this check a `ushort` field happily "encodes" 70_000 as 4_464.
    # Bad values throw a tagged tuple that the generated `encode/1`
    # catches and returns as `{:error, _}`.
    # ---------------------------------------------------------------------

    @doc """
    Validate a scalar about to be written for `field`. Returns the value
    unchanged on success. Throws `{:invalid_scalar, field, kind, value}`
    for a wrong-typed value and `{:scalar_out_of_range, field, kind,
    value}` for an out-of-range integer.
    """
    def check_scalar!(value, kind, field) do
      cond do
        kind == :bool ->
          if is_boolean(value), do: value, else: throw({:invalid_scalar, field, :bool, value})

        # `:nan` / `:infinity` / `:neg_infinity` are this library's
        # spelling of the IEEE 754 specials; `push_f32/2` and
        # `push_f64/2` write their bit patterns directly.
        kind == :f32 or kind == :f64 ->
          if is_number(value) or value in [:nan, :infinity, :neg_infinity],
            do: value,
            else: throw({:invalid_scalar, field, kind, value})

        true ->
          {lo, hi} = scalar_range(kind)

          cond do
            not is_integer(value) -> throw({:invalid_scalar, field, kind, value})
            value < lo or value > hi -> throw({:scalar_out_of_range, field, kind, value})
            true -> value
          end
      end
    end

    @doc """
    Like `check_scalar!/3` but for optional (`= null`) fields, where
    `nil` means "omit the slot" and passes through untouched.
    """
    def check_optional_scalar!(nil, _kind, _field), do: nil
    def check_optional_scalar!(value, kind, field), do: check_scalar!(value, kind, field)

    defp scalar_range(:i8), do: {-0x80, 0x7F}
    defp scalar_range(:u8), do: {0, 0xFF}
    defp scalar_range(:i16), do: {-0x8000, 0x7FFF}
    defp scalar_range(:u16), do: {0, 0xFFFF}
    defp scalar_range(:i32), do: {-0x80000000, 0x7FFFFFFF}
    defp scalar_range(:u32), do: {0, 0xFFFFFFFF}
    defp scalar_range(:i64), do: {-0x8000000000000000, 0x7FFFFFFFFFFFFFFF}
    defp scalar_range(:u64), do: {0, 0xFFFFFFFFFFFFFFFF}

    #@@section verify
    # ---------------------------------------------------------------------
    # Verifier primitives — used by generated `verify/1` to bounds-check
    # every offset before the reader follows it. Returning `:ok` or
    # `{:error, reason}` (no exceptions) keeps the verifier predictable
    # in the face of malicious input.
    # ---------------------------------------------------------------------

    @doc "Check that `buf` is at least `n` bytes long."
    def verify_size(buf, n) when is_binary(buf) and is_integer(n) do
      if byte_size(buf) >= n, do: :ok, else: {:error, {:buffer_too_small, n}}
    end

    @doc "Check that `[off, off+len)` is inside `buf`."
    def verify_bounds(buf, off, len) do
      cond do
        off < 0 -> {:error, {:negative_offset, off}}
        len < 0 -> {:error, {:negative_length, len}}
        off + len > byte_size(buf) -> {:error, {:out_of_bounds, off, len}}
        true -> :ok
      end
    end

    @doc """
    Read a uoffset_t at `pos` and return `{:ok, target_pos}` if the
    target is within the buffer, `{:error, reason}` otherwise.
    """
    def verify_follow_uoffset(buf, pos) do
      with :ok <- verify_bounds(buf, pos, 4) do
        target = pos + read_u32(buf, pos)

        cond do
          target < 0 -> {:error, {:bad_uoffset, pos, target}}
          target >= byte_size(buf) -> {:error, {:bad_uoffset, pos, target}}
          true -> {:ok, target}
        end
      end
    end

    @doc """
    Verify a length-prefixed string at `pos` (where the u32 length
    lives). Checks the length, that the bytes fit, and that the null
    terminator is present.
    """
    def verify_string_at(buf, pos) do
      with :ok <- verify_bounds(buf, pos, 4),
           len = read_u32(buf, pos),
           :ok <- verify_bounds(buf, pos + 4, len + 1) do
        if :binary.at(buf, pos + 4 + len) == 0,
          do: :ok,
          else: {:error, {:missing_null_terminator, pos}}
      end
    end

    @doc """
    Verify a vector of `elem_size`-byte elements at `pos`. Returns
    `{:ok, count}` on success.
    """
    def verify_vector_at(buf, pos, elem_size) do
      with :ok <- verify_bounds(buf, pos, 4),
           count = read_u32(buf, pos),
           :ok <- verify_bounds(buf, pos + 4, count * elem_size) do
        {:ok, count}
      end
    end

    @doc """
    Prepend a path segment (field atom, vector index, or union variant
    atom) onto a verifier result. `:ok` passes through untouched, so
    the success path allocates nothing. A 2-tuple error from one of the
    verify primitives gains a fresh single-segment path; a 3-tuple
    error from a nested `__verify_at__`/`__verify_variant__` call gets
    the segment prepended. Paths build up root-first as the error
    unwinds back to `verify/2`.
    """
    def verify_path(result, seg) do
      case result do
        :ok -> :ok
        {:error, reason} -> {:error, reason, [seg]}
        {:error, reason, path} -> {:error, reason, [seg | path]}
      end
    end

    @doc """
    Check that an inline field at table-relative voffset `off` spanning
    `len` bytes fits inside the table's inline area. The vtable's
    per-slot voffsets are attacker-controlled, so every present inline
    slot must pass this before the reader dereferences it.
    `verify_table_header/2` has already bounded `table_pos +
    inline_size` against the buffer, so passing this check also bounds
    the field against the buffer end.
    """
    def verify_inline_field(inline_size, off, len) do
      if off + len <= inline_size,
        do: :ok,
        else: {:error, {:inline_field_out_of_bounds, off, len, inline_size}}
    end

    @doc """
    Charge `n` bytes against the verifier's visit budget (see
    `limits/2`). Returns `:ok`, or `{:error, :budget_exceeded}` once
    the budget is spent.
    """
    def verify_charge(budget, n) do
      if :atomics.sub_get(budget, 1, n) < 0,
        do: {:error, :budget_exceeded},
        else: :ok
    end

    @doc """
    Charge one table visit against `budget`, then verify the table
    header at `table_pos` (see `verify_table_header/2`).
    """
    def verify_table_header(buf, table_pos, budget) do
      with :ok <- verify_charge(budget, 4) do
        verify_table_header(buf, table_pos)
      end
    end

    @doc """
    Verify a table header at `table_pos`. Returns
    `{:ok, vt_pos, vt_size, inline_size}` so the caller can iterate slots.
    """
    def verify_table_header(buf, table_pos) do
      with :ok <- verify_bounds(buf, table_pos, 4) do
        soffset = read_i32(buf, table_pos)
        vt_pos = table_pos - soffset

        with :ok <- verify_bounds(buf, vt_pos, 4) do
          vt_size = read_u16(buf, vt_pos)
          inline_size = read_u16(buf, vt_pos + 2)

          cond do
            vt_size < 4 ->
              {:error, {:bad_vtable_size, vt_pos, vt_size}}

            rem(vt_size, 2) != 0 ->
              {:error, {:bad_vtable_size, vt_pos, vt_size}}

            true ->
              with :ok <- verify_bounds(buf, vt_pos, vt_size),
                   :ok <- verify_bounds(buf, table_pos, inline_size) do
                {:ok, vt_pos, vt_size, inline_size}
              end
          end
        end
      end
    end

    #@@section core
    # ---------------------------------------------------------------------
    # Builder
    # ---------------------------------------------------------------------

    defmodule Builder do
      <%= BUILDER_MODULEDOC %>

      @type t :: %__MODULE__{
              bytes: iolist(),
              size: non_neg_integer(),
              minalign: pos_integer(),
              current_object: nil | %{start_size: non_neg_integer(), slots: [{pos_integer(), non_neg_integer()}]},
              string_cache: %{optional(binary()) => non_neg_integer()},
              vtables: %{optional(binary()) => non_neg_integer()}
            }

      defstruct bytes: [],
                size: 0,
                minalign: 1,
                current_object: nil,
                # Cache of already-emitted shared strings →
                # `create_shared_string/2` reuses the addr instead of
                # writing the same bytes twice. Set only by
                # `create_shared_string/2`; regular `create_string/2`
                # never consults or touches it.
                string_cache: %{},
                # Cache of already-written vtables: `vt_bin → vt_addr`.
                # `end_table/1` checks for an identical vtable before
                # writing a fresh one; on a hit, the table's soffset
                # references the existing vtable and we skip duplicate
                # vtable bytes. Per the FlatBuffers spec, vtables are
                # deduplicated across a buffer.
                vtables: %{}
    end

    @doc "Create a new builder."
    def new_builder, do: %Builder{}

    @doc "Finalize the builder into the resulting binary."
    def to_binary(%Builder{bytes: bytes}), do: IO.iodata_to_binary(bytes)

    @doc "Current size of the builder."
    def size(%Builder{size: size}), do: size

    # Push a raw binary without alignment.
    defp push_raw(b, bin) when is_binary(bin) do
      case byte_size(bin) do
        0 -> b
        n -> %{b | bytes: [bin | b.bytes], size: b.size + n}
      end
    end

    defp pad_to(pos, n) do
      r = rem(pos, n)
      if r == 0, do: 0, else: n - r
    end

    @doc "Pad until current size is a multiple of `n`, updating minalign."
    def align(b, n) do
      pad = pad_to(b.size, n)

      b
      |> Map.update!(:minalign, &max(&1, n))
      |> push_raw(:binary.copy(<<0>>, pad))
    end

    @doc """
    Pad so that pushing `len` more bytes will land at a multiple of `n`.
    Equivalent to `align(b.size + len, n)` but without writing those bytes.
    """
    def pre_align(b, len, n) do
      pad = pad_to(b.size + len, n)

      b
      |> Map.update!(:minalign, &max(&1, n))
      |> push_raw(:binary.copy(<<0>>, pad))
    end

    # Scalar pushes — return %Builder{} only (the addr is `b.size` after the call).

    def push_u8(b, v), do: b |> align(1) |> push_raw(<<v::8>>)
    def push_i8(b, v), do: b |> align(1) |> push_raw(<<v::signed-8>>)
    def push_u16(b, v), do: b |> align(2) |> push_raw(<<v::little-16>>)
    def push_i16(b, v), do: b |> align(2) |> push_raw(<<v::little-signed-16>>)
    def push_u32(b, v), do: b |> align(4) |> push_raw(<<v::little-32>>)
    def push_i32(b, v), do: b |> align(4) |> push_raw(<<v::little-signed-32>>)
    def push_u64(b, v), do: b |> align(8) |> push_raw(<<v::little-64>>)
    def push_i64(b, v), do: b |> align(8) |> push_raw(<<v::little-signed-64>>)
    # NaN/Infinity have no regular-float representation in Erlang, so we
    # write the canonical IEEE 754 bit pattern directly.
    def push_f32(b, :nan), do: b |> align(4) |> push_raw(<<0x7FC00000::little-32>>)
    def push_f32(b, :infinity), do: b |> align(4) |> push_raw(<<0x7F800000::little-32>>)
    def push_f32(b, :neg_infinity), do: b |> align(4) |> push_raw(<<0xFF800000::little-32>>)
    def push_f32(b, v), do: b |> align(4) |> push_raw(<<v::little-float-32>>)

    def push_f64(b, :nan), do: b |> align(8) |> push_raw(<<0x7FF8000000000000::little-64>>)

    def push_f64(b, :infinity),
      do: b |> align(8) |> push_raw(<<0x7FF0000000000000::little-64>>)

    def push_f64(b, :neg_infinity),
      do: b |> align(8) |> push_raw(<<0xFFF0000000000000::little-64>>)

    def push_f64(b, v), do: b |> align(8) |> push_raw(<<v::little-float-64>>)
    def push_bool(b, v), do: push_u8(b, if(v, do: 1, else: 0))

    # ---------------------------------------------------------------------
    # Strings
    # ---------------------------------------------------------------------

    @doc "Create a string in the buffer. Returns `{builder, addr}`."
    def create_string(b, str) when is_binary(str) do
      len = byte_size(str)
      b = pre_align(b, len + 1, 4)
      b = push_raw(b, <<0>>)
      b = push_raw(b, str)
      b = b |> Map.update!(:minalign, &max(&1, 4)) |> push_raw(<<len::little-32>>)
      {b, b.size}
    end

    @doc """
    Like `create_string/2`, but consults the builder's string cache:
    if the same string has already been written via a previous
    `create_shared_string/2` call in this buffer, its address is
    reused and no new bytes are written. Used for fields tagged
    `(shared)`.
    """
    def create_shared_string(b, str) when is_binary(str) do
      case Map.fetch(b.string_cache, str) do
        {:ok, addr} ->
          {b, addr}

        :error ->
          {b, addr} = create_string(b, str)
          {%{b | string_cache: Map.put(b.string_cache, str, addr)}, addr}
      end
    end

    # ---------------------------------------------------------------------
    # Standalone structs (used by union variants of struct type)
    # ---------------------------------------------------------------------

    @doc """
    Push a struct's pre-serialized bytes as a standalone object, aligned
    to `struct_align`. Returns `{builder, addr}` so the caller can use
    `addr` as a uoffset target. Used by union variants of struct type
    (struct-in-table is inline; struct-in-union is referenced by offset).
    """
    def create_struct(b, bin, struct_align) when is_binary(bin) do
      b =
        b
        |> align(struct_align)
        |> push_raw(bin)

      {b, b.size}
    end

    # ---------------------------------------------------------------------
    # Vectors
    # ---------------------------------------------------------------------

    @doc """
    Open a vector of `count` elements with the given element size and
    alignment. Caller pushes elements in REVERSE index order (last element
    first), then calls `end_vector/2`.
    """
    def start_vector(b, count, elem_size, elem_align) do
      total = count * elem_size

      b
      |> pre_align(total, 4)
      |> pre_align(total, elem_align)
    end

    @doc "Write the vector's count. Returns `{builder, addr}` where addr points to the count."
    def end_vector(b, count) do
      b =
        b
        |> Map.update!(:minalign, &max(&1, 4))
        |> push_raw(<<count::little-32>>)

      {b, b.size}
    end

    @doc "Convenience: build a vector of scalars in one call."
    def create_scalar_vector(b, values, elem_size, elem_align, push_fn) do
      count = length(values)
      b = start_vector(b, count, elem_size, elem_align)

      b =
        values
        |> Enum.reverse()
        |> Enum.reduce(b, fn v, acc -> push_fn.(acc, v) end)

      end_vector(b, count)
    end

    @doc """
    Build a vector of uoffsets (already-written sub-objects: strings,
    tables). `addrs` is a list of addresses in source order. A `nil`
    address is a NONE element in a vector of unions: its slot stores
    uoffset 0, and readers honor the parallel type vector's 0
    discriminator instead of following the offset.
    """
    def create_offset_vector(b, addrs) do
      count = length(addrs)
      b = start_vector(b, count, 4, 4)
      # Push offsets in reverse order. Each uoffset stored value =
      # (size after this push) - target_addr.
      b =
        addrs
        |> Enum.reverse()
        |> Enum.reduce(b, fn addr, acc ->
          acc = align(acc, 4)
          uoff = if addr == nil, do: 0, else: acc.size + 4 - addr
          push_raw(acc, <<uoff::little-32>>)
        end)

      end_vector(b, count)
    end

    # ---------------------------------------------------------------------
    # Tables
    # ---------------------------------------------------------------------

    @doc "Begin a table. The matching `end_table/1` finalizes it."
    def start_table(b) do
      if b.current_object != nil, do: raise(ArgumentError, "table already in progress")
      # Align to uoffset_t up front so the inline area has the same
      # leading-pad shape across instances of the same table type.
      # Without this, two tables with identical field sets can end up
      # with different `table_object_size` values in their vtables
      # (because one started 4-aligned and the other started off by
      # 2 bytes), defeating vtable dedup.
      b = align(b, 4)
      %{b | current_object: %{start_size: b.size, slots: []}}
    end

    @doc "Record that `slot_num` (vtable byte offset) is filled at `field_addr`."
    def slot(b, slot_num, field_addr) do
      obj = b.current_object
      %{b | current_object: %{obj | slots: [{slot_num, field_addr} | obj.slots]}}
    end

    @doc """
    Push a scalar field with vtable slot tracking. If `value == default`,
    the field is omitted from the vtable (so decoders fall back to default).
    """
    def add_field_scalar(b, slot_num, value, default, push_fn) do
      if value == default do
        b
      else
        b = push_fn.(b, value)
        slot(b, slot_num, b.size)
      end
    end

    @doc """
    Push a uoffset field pointing at a previously-built sub-object (string,
    vector, table). `target_addr` of `nil` means the field is omitted.
    """
    def add_field_offset(b, slot_num, target_addr) do
      case target_addr do
        nil ->
          b

        addr ->
          b = align(b, 4)
          uoff = b.size + 4 - addr
          b = push_raw(b, <<uoff::little-32>>)
          slot(b, slot_num, b.size)
      end
    end

    @doc """
    Push inline struct bytes as a field. `bin` is the serialized struct.
    """
    def add_field_struct(b, slot_num, bin, struct_align) do
      b = align(b, struct_align)
      b = push_raw(b, bin)
      slot(b, slot_num, b.size)
    end

    @doc "Finish a table; returns `{builder, table_addr}`."
    def end_table(b) do
      obj = b.current_object
      slots = obj.slots
      start_size = obj.start_size

      max_slot =
        case slots do
          [] -> 0
          _ -> slots |> Enum.map(&elem(&1, 0)) |> Enum.max()
        end

      num_field_slots =
        cond do
          max_slot < 4 -> 0
          true -> div(max_slot - 4, 2) + 1
        end

      max_voffset = 4 + num_field_slots * 2

      b = align(b, 4)
      s_addr = b.size + 4
      table_object_size = s_addr - start_size

      locs_by_slot = Map.new(slots)

      entries =
        if num_field_slots == 0 do
          []
        else
          for i <- 0..(num_field_slots - 1) do
            slot_num = 4 + i * 2

            case Map.fetch(locs_by_slot, slot_num) do
              {:ok, f_addr} -> <<s_addr - f_addr::little-16>>
              :error -> <<0::little-16>>
            end
          end
        end

      vt_bin =
        IO.iodata_to_binary([
          <<max_voffset::little-16>>,
          <<table_object_size::little-16>>,
          entries
        ])

      # Per the FlatBuffers spec, identical vtables are deduplicated:
      # if a vtable with these exact bytes was emitted earlier, the
      # new table points at it instead of pushing a copy. The table's
      # signed soffset is `table_pos - vt_pos` in the final buffer;
      # with `pos = final_size - addr` that reduces to
      # `v_addr - s_addr`. A fresh vtable is pushed right after the
      # soffset (higher addr), giving a positive soffset; a reused
      # vtable was pushed earlier (lower addr, i.e. later in the
      # final buffer), giving a negative one. Readers compute
      # `vt_pos = table_pos - soffset`, which handles both signs.
      case Map.fetch(b.vtables, vt_bin) do
        {:ok, existing_v_addr} ->
          # Reuse: only push the soffset_t.
          soffset_value = existing_v_addr - s_addr
          b = push_raw(b, <<soffset_value::little-signed-32>>)
          {%{b | current_object: nil}, s_addr}

        :error ->
          # Fresh vtable: push soffset first, then the vtable bytes.
          v_addr = s_addr + max_voffset
          soffset_value = v_addr - s_addr

          b = push_raw(b, <<soffset_value::little-signed-32>>)

          b =
            b
            |> Map.update!(:minalign, &max(&1, 2))
            |> push_raw(vt_bin)

          {%{b | current_object: nil, vtables: Map.put(b.vtables, vt_bin, v_addr)}, s_addr}
      end
    end

    # ---------------------------------------------------------------------
    # Finish
    # ---------------------------------------------------------------------

    @doc """
    Finalize the buffer. Writes the root uoffset, optional file_identifier,
    optional size prefix, with appropriate alignment.
    """
    def finish(b, root_addr, opts \\ []) do
      file_id = Keyword.get(opts, :file_identifier)
      size_prefix? = Keyword.get(opts, :size_prefix, false)

      total =
        4 +
          if(file_id, do: 4, else: 0) +
          if(size_prefix?, do: 4, else: 0)

      b = pre_align(b, total, b.minalign)

      b =
        if file_id do
          push_raw(b, file_id)
        else
          b
        end

      uoff = b.size + 4 - root_addr
      b = push_raw(b, <<uoff::little-32>>)

      b =
        if size_prefix? do
          push_raw(b, <<b.size::little-32>>)
        else
          b
        end

      b
    end
  end
  '''

  # The template is cut into named sections at `#@@section NAME` marker
  # lines so optional helper groups can be left out of the emitted
  # module. Text before the first marker belongs to `core`.
  @sections @template
            |> String.split(~r/^ *#@@section (?=\w+$)/m)
            |> then(fn [first | rest] ->
              [{"core", first} | Enum.map(rest, &List.to_tuple(String.split(&1, "\n", parts: 2)))]
            end)

  @optional_sections ~w(hash search verify)a

  @doc false
  # The template text of every section called `name`, for the compact
  # flavor (`Flatbuf.Codegen.CompactWire`), which shares the limits and
  # verifier sections with this module.
  @spec section(String.t()) :: String.t()
  def section(name) when is_binary(name) do
    for {^name, text} <- @sections, into: "", do: text
  end

  @doc """
  Generate the wire helper module source.

  Returns `{module_name_atom, source_string}`.

  Options:

    * `:moduledoc` (default `true`) — `false` emits `@moduledoc false`.
    * `:hash` (default `true`) — include the FNV helpers backing the
      `(hash: "…")` field attribute.
    * `:search` (default `true`) — include the binary search backing
      the `find_<field>_by_<key>/3` accessors.
    * `:verify` (default `true`) — include the verifier primitives.
  """
  @spec generate(module(), keyword()) :: {module(), String.t()}
  def generate(module_name, opts \\ []) when is_atom(module_name) do
    dropped = for s <- @optional_sections, not Keyword.get(opts, s, true), do: Atom.to_string(s)

    template =
      for {name, text} <- @sections, name not in dropped, into: "", do: text

    moduledoc =
      Flatbuf.Codegen.moduledoc(opts, "Generated FlatBuffers wire helper. Do not edit by hand.")

    src =
      fill_template(template, %{
        "MODULE" => inspect(module_name),
        "MODULEDOC" => moduledoc,
        "BUILDER_MODULEDOC" => Flatbuf.Codegen.moduledoc(opts, "FlatBuffers builder state.")
      })

    {module_name, src}
  end

  # Fill every `<%= NAME %>` hole in the template with its value from
  # `holes`. This is deliberately *not* EEx evaluation: the template
  # body is a complete Elixir module held in a `~S` sigil, and nothing
  # in it should be evaluated (or even tokenized) at generation time —
  # plain validated substitution keeps any future `#{}`/`<%` text in
  # the body inert.
  #
  # Fails loudly in both directions: a hole name that never matches
  # the template raises (stale key after a template edit), and any
  # `<%` left after substitution raises (misspelled or unknown marker
  # in the template).
  @spec fill_template(String.t(), %{String.t() => String.t()}) :: String.t()
  defp fill_template(template, holes) do
    filled =
      Enum.reduce(holes, template, fn {name, value}, acc ->
        marker = "<%= #{name} %>"

        if not String.contains?(acc, marker) do
          raise ArgumentError, "wire template has no #{inspect(marker)} hole"
        end

        String.replace(acc, marker, value)
      end)

    case :binary.match(filled, "<%") do
      :nomatch ->
        filled

      {pos, _len} ->
        context = binary_part(filled, pos, min(40, byte_size(filled) - pos))
        raise ArgumentError, "unfilled hole in wire template at byte #{pos}: #{inspect(context)}"
    end
  end
end
