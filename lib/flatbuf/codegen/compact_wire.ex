defmodule Flatbuf.Codegen.CompactWire do
  @moduledoc """
  The wire helpers behind the single-module output.

  Same job as `Flatbuf.Codegen.Wire` — and the same bytes on the wire —
  but shaped for a module where every helper is private and anything
  unused is dropped:

    * one small function per scalar kind (`read_i64/2`, `check_i64/2`,
      `pack_i64/3`, `put_i64/3`, …) instead of helpers that dispatch on
      a kind atom, so a schema that never uses `ushort` carries no
      `ushort` code at all (and no clause dialyzer can prove dead);
    * readers that match on the buffer directly instead of slicing it
      with `binary_part/3` first, and whole-vector readers that walk a
      sub-binary once;
    * a builder that writes a vector body as one binary and assembles
      the vtable without intermediate maps or lists.

  The decoder threads its visit budget through as a plain integer
  rather than charging a shared `:atomics` counter. The verifier
  section is shared with the regular Wire template. The emitted module is only ever an intermediate: the
  single-module generator folds its functions into the output as
  private `wire_*` functions.
  """

  alias Flatbuf.Codegen.Wire

  # {kind, byte size, bit-syntax spec, min, max}
  @ints [
    {:u8, 1, "8", 0, 0xFF},
    {:i8, 1, "signed-8", -0x80, 0x7F},
    {:u16, 2, "little-16", 0, 0xFFFF},
    {:i16, 2, "little-signed-16", -0x8000, 0x7FFF},
    {:u32, 4, "little-32", 0, 0xFFFFFFFF},
    {:i32, 4, "little-signed-32", -0x80000000, 0x7FFFFFFF},
    {:u64, 8, "little-64", 0, 0xFFFFFFFFFFFFFFFF},
    {:i64, 8, "little-signed-64", -0x8000000000000000, 0x7FFFFFFFFFFFFFFF}
  ]

  # Comfortably inside the range of immediate ("small") integers on a
  # 64-bit VM.
  @immediate 0x3FFFFFFFFFFFFFF

  # {kind, byte size, quiet NaN, +inf, -inf}
  @floats [
    {:f32, 4, "0x7FC00000", "0x7F800000", "0xFF800000"},
    {:f64, 8, "0x7FF8000000000000", "0x7FF0000000000000", "0xFFF0000000000000"}
  ]

  @hashes [
    {"fnv1_32", "fnv1", "0x811C9DC5, 0x01000193, 0xFFFFFFFF"},
    {"fnv1a_32", "fnv1a", "0x811C9DC5, 0x01000193, 0xFFFFFFFF"},
    {"fnv1_64", "fnv1", "0xCBF29CE484222325, 0x00000100000001B3, 0xFFFFFFFFFFFFFFFF"},
    {"fnv1a_64", "fnv1a", "0xCBF29CE484222325, 0x00000100000001B3, 0xFFFFFFFFFFFFFFFF"}
  ]

  @head ~S'''
  defmodule <%= MODULE %> do
    @moduledoc false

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
              follow_uoffset: 2,
              vt_slot: 4,
              pad_to: 2,
              put: 2,
              field: 4,
              charge_table: 2,
              charge: 2}

    # ---------------------------------------------------------------------
    # Readers
    #
    # Each one matches at an offset into the whole buffer: no sub-binary
    # is created for the bytes read. A read outside the buffer (or at a
    # negative offset) fails the match, which the generated `decode`
    # reports as `{:error, {:malformed_buffer, %MatchError{}}}`.
    # ---------------------------------------------------------------------

    def read_bool(buf, off), do: read_u8(buf, off) != 0

    def vec_bool(<<v::8, rest::binary>>), do: [v != 0 | vec_bool(rest)]
    def vec_bool(<<>>), do: []

    def f32_from_bits(0x7F800000), do: :infinity
    def f32_from_bits(0xFF800000), do: :neg_infinity

    def f32_from_bits(raw) do
      # Any other exponent=255 pattern is a NaN.
      if Bitwise.band(raw, 0x7F800000) == 0x7F800000 do
        :nan
      else
        <<v::little-float-32>> = <<raw::little-32>>
        v
      end
    end

    def f64_from_bits(0x7FF0000000000000), do: :infinity
    def f64_from_bits(0xFFF0000000000000), do: :neg_infinity

    def f64_from_bits(raw) do
      if Bitwise.band(raw, 0x7FF0000000000000) == 0x7FF0000000000000 do
        :nan
      else
        <<v::little-float-64>> = <<raw::little-64>>
        v
      end
    end

    def follow_uoffset(buf, off), do: off + read_u32(buf, off)

    def root_table_pos(buf), do: follow_uoffset(buf, 0)

    # The voffset stored for `slot` in the vtable at `vt` (whose size
    # the caller has already read as `vt_size`), or 0 when the vtable
    # ends before that slot. Generated table decoders locate the
    # vtable once and ask for each field's slot through this.
    def vt_slot(buf, vt, vt_size, slot) do
      if slot < vt_size, do: read_u16(buf, vt + slot), else: 0
    end

    def read_vtable_field(buf, table_pos, slot) do
      vt = table_pos - read_i32(buf, table_pos)
      vt_slot(buf, vt, read_u16(buf, vt), slot)
    end

    def read_string_at(buf, pos) do
      <<_::binary-size(^pos), len::little-32, str::binary-size(len), _::binary>> = buf
      str
    end

    def read_vector_count(buf, pos), do: read_u32(buf, pos)

    def vector_elem_pos(pos, i, elem_size), do: pos + 4 + i * elem_size

    # `count` strings whose uoffsets start at `pos`.
    def vec_strings(_buf, _pos, 0), do: []

    def vec_strings(buf, pos, count) do
      [read_string_at(buf, follow_uoffset(buf, pos)) | vec_strings(buf, pos + 4, count - 1)]
    end

  '''

  @limits ~S'''
    # ---------------------------------------------------------------------
    # Decode / verify limits
    #
    # FlatBuffers offsets only point forward, so a buffer can never
    # contain a cycle — but it can legally point at one subtree many
    # times. Nest that a few levels deep and a tiny buffer describes an
    # exponentially large tree. Every generated decoder and verifier
    # therefore carries a nesting depth and a visit budget and stops
    # cleanly once either runs out.
    #
    # The budget is counted in bytes of buffer visited: 4 per table
    # (its soffset — the least a table occupies) and the element size
    # per vector element. Visiting every part of a buffer once can
    # therefore never cost more than the buffer's size, which is the
    # default budget; only repeated visits to shared data exceed it.
    #
    # The decoder threads the remaining budget through as an integer
    # (each table decoder returns `{value, budget}`); the verifier,
    # whose results are `:ok | {:error, …}`, shares an `:atomics`
    # counter instead.
    # ---------------------------------------------------------------------

    defp limit_opts(buf, opts) do
      max_depth =
        case Keyword.get(opts, :max_depth, 64) do
          n when is_integer(n) and n >= 0 ->
            n

          other ->
            raise ArgumentError,
                  ":max_depth must be a non-negative integer, got: " <> inspect(other)
        end

      budget =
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

      {max_depth, budget}
    end

    # `{max_depth, budget}` for a decode. "Infinity" is capped where
    # the arithmetic stays on immediate integers; no decode lives long
    # enough to spend it.
    def decode_limits(buf, []), do: {64, max(byte_size(buf), 1024)}

    def decode_limits(buf, opts) do
      {max_depth, budget} = limit_opts(buf, opts)
      {max_depth, min(budget, 0x3FFFFFFFFFFFFFF)}
    end

    # `{max_depth, counter}` for a verify.
    def limits(buf, opts) do
      {max_depth, initial} = limit_opts(buf, opts)
      budget = :atomics.new(1, signed: true)
      :atomics.put(budget, 1, initial)
      {max_depth, budget}
    end

    # Account for entering one table during decode: returns the budget
    # left, or throws `{:flatbuf_limit, :depth_exceeded}` /
    # `{:flatbuf_limit, :budget_exceeded}`, which the generated
    # `decode` turns into an `{:error, reason}` tuple.
    def charge_table(depth, budget) when depth > 0 and budget >= 4, do: budget - 4
    def charge_table(depth, _budget) when depth <= 0, do: throw({:flatbuf_limit, :depth_exceeded})
    def charge_table(_depth, _budget), do: throw({:flatbuf_limit, :budget_exceeded})

    # Charge `n` bytes (vector elements) against the decode budget.
    def charge(budget, n) when n <= budget, do: budget - n
    def charge(_budget, _n), do: throw({:flatbuf_limit, :budget_exceeded})

  '''

  @tail ~S'''
    # ---------------------------------------------------------------------
    # Encode-side scalar validation. Binary construction truncates
    # out-of-range integers silently, so every scalar headed for the
    # wire passes its kind's `check_*` first; a bad value throws a
    # tagged tuple that the generated `encode` returns as `{:error, _}`.
    # ---------------------------------------------------------------------

    defp scalar_error(value, kind, field) when is_integer(value),
      do: throw({:scalar_out_of_range, field, kind, value})

    defp scalar_error(value, kind, field), do: throw({:invalid_scalar, field, kind, value})

    def check_bool(value, _field) when is_boolean(value), do: value
    def check_bool(value, field), do: throw({:invalid_scalar, field, :bool, value})

    def pack_bool([v | rest], field, acc) do
      pack_bool(rest, field, <<acc::binary, if(check_bool(v, field), do: 1, else: 0)::8>>)
    end

    def pack_bool([], _field, acc), do: acc

    # ---------------------------------------------------------------------
    # Builder
    #
    # A buffer is written back to front: `bytes` is iodata whose head is
    # the most recently written (lowest-address) piece, and an object's
    # address is the builder `size` right after it was written.
    # ---------------------------------------------------------------------

    def new_builder do
      %{bytes: [], size: 0, minalign: 1, current_object: nil, string_cache: %{}, vtables: %{}}
    end

    def to_binary(%{bytes: bytes}), do: IO.iodata_to_binary(bytes)

    defp pad_to(pos, n) do
      case rem(pos, n) do
        0 -> 0
        r -> n - r
      end
    end

    defp put(b, bin), do: %{b | bytes: [bin | b.bytes], size: b.size + byte_size(bin)}

    # Pad so that `len` more bytes end on a multiple of `n`.
    def pre_align(%{size: size, minalign: minalign} = b, len, n) do
      case pad_to(size + len, n) do
        0 when n > minalign ->
          %{b | minalign: n}

        0 ->
          b

        pad ->
          %{
            b
            | bytes: [<<0::size(pad)-unit(8)>> | b.bytes],
              size: size + pad,
              minalign: max(minalign, n)
          }
      end
    end

    # Write `bin` at a multiple of `n`.
    defp push(%{bytes: bytes, size: size, minalign: minalign} = b, n, bin) do
      case rem(size, n) do
        0 ->
          %{b | bytes: [bin | bytes], size: size + byte_size(bin), minalign: max(minalign, n)}

        r ->
          %{
            b
            | bytes: [bin, <<0::size(n - r)-unit(8)>> | bytes],
              size: size + n - r + byte_size(bin),
              minalign: max(minalign, n)
          }
      end
    end

    # Write `bin` at a multiple of `n` as the field of the table in
    # progress that lives in vtable slot `slot`.
    defp field(b, slot, n, bin) do
      %{bytes: bytes, size: size, minalign: minalign, current_object: {start, slots}} = b
      case rem(size, n) do
        0 ->
          addr = size + byte_size(bin)

          %{
            b
            | bytes: [bin | bytes],
              size: addr,
              minalign: max(minalign, n),
              current_object: {start, [{slot, addr} | slots]}
          }

        r ->
          addr = size + n - r + byte_size(bin)

          %{
            b
            | bytes: [bin, <<0::size(n - r)-unit(8)>> | bytes],
              size: addr,
              minalign: max(minalign, n),
              current_object: {start, [{slot, addr} | slots]}
          }
      end
    end

    def put_bool(b, slot, v), do: field(b, slot, 1, if(v, do: <<1>>, else: <<0>>))

    def add_bool(b, _slot, v, default) when v == default, do: b
    def add_bool(b, slot, v, _default), do: put_bool(b, slot, v)

    def create_string(%{size: size, minalign: minalign} = b, str) when is_binary(str) do
      len = byte_size(str)
      pad = pad_to(size + len + 1, 4)
      addr = size + pad + len + 5

      b = %{
        b
        | bytes: [<<len::little-32>>, str, <<0::size(pad + 1)-unit(8)>> | b.bytes],
          size: addr,
          minalign: max(minalign, 4)
      }

      {b, addr}
    end

    def create_shared_string(b, str) when is_binary(str) do
      case b.string_cache do
        %{^str => addr} ->
          {b, addr}

        cache ->
          {b, addr} = create_string(b, str)
          {%{b | string_cache: Map.put(cache, str, addr)}, addr}
      end
    end

    # `list` as strings, written in order; returns the addresses in
    # REVERSE order — the shape `offset_vector/2` consumes.
    def create_strings(b, [str | rest], addrs) do
      {b, addr} = create_string(b, str)
      create_strings(b, rest, [addr | addrs])
    end

    def create_strings(b, [], addrs), do: {b, addrs}

    def create_struct(b, bin, struct_align) when is_binary(bin) do
      b = push(b, struct_align, bin)
      {b, b.size}
    end

    # A vector of `count` elements already serialized back to back in
    # `body` (iodata of `count * elem_size` bytes). Returns
    # `{builder, addr}`.
    def create_vector(b, body, count, elem_size, elem_align) do
      total = count * elem_size
      b = b |> pre_align(total, 4) |> pre_align(total, elem_align)
      addr = b.size + total + 4
      {%{b | bytes: [<<count::little-32>>, body | b.bytes], size: addr}, addr}
    end

    # A vector of uoffsets to already-written objects, given their
    # addresses in REVERSE element order (last element first).
    def offset_vector(b, rev_addrs) do
      b = pre_align(b, length(rev_addrs) * 4, 4)
      {body, count, size} = offsets(rev_addrs, b.size, [], 0)
      addr = size + 4
      {%{b | bytes: [<<count::little-32>>, body | b.bytes], size: addr}, addr}
    end

    defp offsets([addr | rest], size, acc, count),
      do: offsets(rest, size + 4, [<<size + 4 - addr::little-32>> | acc], count + 1)

    defp offsets([], size, acc, count), do: {acc, count, size}

    # The value vector of a vector of unions: as `offset_vector/2`, but
    # a `nil` address is a NONE element. Its slot stores 0, and readers
    # honor the type vector instead of following it.
    def union_offset_vector(b, rev_addrs) do
      b = pre_align(b, length(rev_addrs) * 4, 4)
      {body, count, size} = union_offsets(rev_addrs, b.size, [], 0)
      addr = size + 4
      {%{b | bytes: [<<count::little-32>>, body | b.bytes], size: addr}, addr}
    end

    defp union_offsets([addr | rest], size, acc, count) do
      uoff = if addr == nil, do: 0, else: size + 4 - addr
      union_offsets(rest, size + 4, [<<uoff::little-32>> | acc], count + 1)
    end

    defp union_offsets([], size, acc, count), do: {acc, count, size}

    def start_table(%{current_object: nil} = b) do
      # Align up front so two tables with the same fields get the same
      # inline size, and therefore share one vtable.
      b = pre_align(b, 0, 4)
      %{b | current_object: {b.size, []}}
    end

    def start_table(_b), do: raise(ArgumentError, "table already in progress")

    def add_field_offset(b, _slot, nil), do: b

    def add_field_offset(%{size: size} = b, slot, addr) do
      field(b, slot, 4, <<size + pad_to(size, 4) + 4 - addr::little-32>>)
    end

    def add_field_struct(b, slot, bin, struct_align), do: field(b, slot, struct_align, bin)

    def end_table(%{current_object: {start, slots}} = b) do
      b = pre_align(b, 0, 4)
      s_addr = b.size + 4
      write_table(b, [s_addr - start | vt_offsets(:lists.keysort(1, slots), 4, s_addr)], s_addr)
    end

    # A table without fields, start to end.
    def empty_table(%{current_object: nil} = b) do
      b = pre_align(b, 0, 4)
      write_table(b, [4], b.size + 4)
    end

    # Write the table's soffset at `s_addr` and, unless an identical
    # one exists, its vtable. `vt` is the vtable as a list: the table's
    # inline size, then one voffset per slot. Identical vtables are
    # shared, and most tables of a buffer hit an earlier one — the list
    # is the lookup key, so a hit builds no binary at all. The soffset
    # points back at the earlier copy (negative) or at a fresh one
    # written right after the table (positive).
    defp write_table(b, vt, s_addr) do
      case b.vtables do
        %{^vt => v_addr} ->
          b = %{
            b
            | bytes: [<<v_addr - s_addr::little-signed-32>> | b.bytes],
              size: s_addr,
              current_object: nil
          }

          {b, s_addr}

        vtables ->
          vt_size = length(vt) * 2 + 2
          v_addr = s_addr + vt_size

          b = %{
            b
            | bytes: [
                <<vt_size::little-16>>,
                vt_bytes(vt),
                <<vt_size::little-signed-32>> | b.bytes
              ],
              size: v_addr,
              minalign: max(b.minalign, 2),
              current_object: nil,
              vtables: Map.put(vtables, vt, v_addr)
          }

          {b, s_addr}
      end
    end

    # voffsets for slots 4, 6, … up to the highest slot written; 0 for
    # a slot the table left out.
    defp vt_offsets([{slot, addr} | rest], slot, s_addr),
      do: [s_addr - addr | vt_offsets(rest, slot + 2, s_addr)]

    defp vt_offsets([{slot, _addr} | _] = slots, next, s_addr) when slot > next,
      do: [0 | vt_offsets(slots, next + 2, s_addr)]

    defp vt_offsets([], _next, _s_addr), do: []

    # Little-endian u16s as a byte list (iodata).
    defp vt_bytes([v | rest]), do: [Bitwise.band(v, 0xFF), Bitwise.band(Bitwise.bsr(v, 8), 0xFF) | vt_bytes(rest)]
    defp vt_bytes([]), do: []

    def finish(b, root_addr, opts \\ []) do
      file_id = Keyword.get(opts, :file_identifier)
      size_prefix? = Keyword.get(opts, :size_prefix, false)

      total =
        4 +
          if(file_id, do: 4, else: 0) +
          if(size_prefix?, do: 4, else: 0)

      b = pre_align(b, total, b.minalign)
      b = if file_id, do: put(b, file_id), else: b
      b = put(b, <<b.size + 4 - root_addr::little-32>>)
      if size_prefix?, do: put(b, <<b.size::little-32>>), else: b
    end
  end
  '''

  @doc """
  Generate the compact wire helper module source. Returns
  `{module, source}`.

  Options: `:verify` (default `true`) — include the verifier
  primitives.
  """
  @spec generate(module(), keyword()) :: {module(), String.t()}
  def generate(module, opts \\ []) when is_atom(module) do
    verify = if Keyword.get(opts, :verify, true), do: verify_section(), else: ""

    source =
      IO.iodata_to_binary([
        String.replace(@head, "<%= MODULE %>", inspect(module)),
        Enum.map(@ints, &int_helpers/1),
        Enum.map(@floats, &float_helpers/1),
        Enum.map(@hashes, &hash_helpers/1),
        hash_loops(),
        @limits,
        verify,
        @tail
      ])

    {module, source}
  end

  # The regular Wire template's verifier primitives, minus two
  # defensive branches. There the primitives are public API; here
  # every caller is generated code that only passes non-negative
  # lengths and positions, and in a module of private functions
  # dialyzer reports a branch like that as dead. `verify_leaf/2` is
  # `verify_path/2` for results that cannot carry a path yet.
  defp verify_section() do
    "verify"
    |> Wire.section()
    |> drop!("len < 0 -> {:error, {:negative_length, len}}")
    |> drop!("target < 0 -> {:error, {:bad_uoffset, pos, target}}")
    |> Kernel.<>("""
      def verify_leaf(:ok, _seg), do: :ok
      def verify_leaf({:error, reason}, seg), do: {:error, reason, [seg]}

    """)
  end

  # Remove the one line consisting of `code`.
  defp drop!(text, code) do
    case String.split(text, ~r/^ *#{Regex.escape(code)}\n/m) do
      [before, rest] -> before <> rest
      _ -> raise ArgumentError, "wire verify section has no single line #{inspect(code)}"
    end
  end

  defp int_helpers({kind, size, spec, lo, hi}) do
    vec =
      if kind == :u8 do
        "def vec_u8(bin), do: :binary.bin_to_list(bin)"
      else
        """
        def vec_#{kind}(<<v::#{spec}, rest::binary>>), do: [v | vec_#{kind}(rest)]
        def vec_#{kind}(<<>>), do: []
        """
      end

    # A 64-bit bound does not fit an immediate integer, and comparing
    # against a boxed one is slow: values in the immediate range
    # (nearly all of them) are accepted by a first clause whose bounds
    # are immediate integers themselves.
    fast =
      if size == 8 do
        """
        def check_#{kind}(value, _field)
            when is_integer(value) and value >= #{max(lo, -@immediate)} and value <= #{@immediate},
            do: value

        """
      else
        ""
      end

    check = """
    #{fast}def check_#{kind}(value, _field) when is_integer(value) and value >= #{lo} and value <= #{hi},
      do: value

    def check_#{kind}(value, field), do: scalar_error(value, #{inspect(kind)}, field)
    """

    """
      def read_#{kind}(buf, off) do
        <<_::binary-size(^off), v::#{spec}, _::binary>> = buf
        v
      end

      #{vec}

      #{check}

      def pack_#{kind}([v | rest], field, acc),
        do: pack_#{kind}(rest, field, <<acc::binary, check_#{kind}(v, field)::#{spec}>>)

      def pack_#{kind}([], _field, acc), do: acc

      def put_#{kind}(b, slot, v), do: field(b, slot, #{size}, <<v::#{spec}>>)

      def add_#{kind}(b, _slot, v, default) when v == default, do: b
      def add_#{kind}(b, slot, v, _default), do: put_#{kind}(b, slot, v)

    """
  end

  # NaN / Infinity have no Elixir float: they are read from, and
  # written as, their raw bit patterns and surface as atoms.
  defp float_helpers({kind, size, nan, inf, neg_inf}) do
    bits = size * 8

    """
      def read_#{kind}(buf, off) do
        <<_::binary-size(^off), raw::little-#{bits}, _::binary>> = buf
        #{kind}_from_bits(raw)
      end

      def vec_#{kind}(<<raw::little-#{bits}, rest::binary>>),
        do: [#{kind}_from_bits(raw) | vec_#{kind}(rest)]

      def vec_#{kind}(<<>>), do: []

      def check_#{kind}(value, _field)
          when is_number(value) or value == :nan or value == :infinity or value == :neg_infinity,
          do: value

      def check_#{kind}(value, field), do: throw({:invalid_scalar, field, #{inspect(kind)}, value})

      def #{kind}_bin(:nan), do: <<#{nan}::little-#{bits}>>
      def #{kind}_bin(:infinity), do: <<#{inf}::little-#{bits}>>
      def #{kind}_bin(:neg_infinity), do: <<#{neg_inf}::little-#{bits}>>
      def #{kind}_bin(v), do: <<v::little-float-#{bits}>>

      def pack_#{kind}([v | rest], field, acc),
        do: pack_#{kind}(rest, field, <<acc::binary, #{kind}_bin(check_#{kind}(v, field))::binary>>)

      def pack_#{kind}([], _field, acc), do: acc

      def put_#{kind}(b, slot, v), do: field(b, slot, #{size}, #{kind}_bin(v))

      def add_#{kind}(b, _slot, v, default) when v == default, do: b
      def add_#{kind}(b, slot, v, _default), do: put_#{kind}(b, slot, v)

    """
  end

  # `(hash: "…")` fields accept the source string in place of the
  # integer; anything else passes through to the scalar check.
  defp hash_helpers({alg, loop, params}) do
    """
      def maybe_#{alg}(value) when is_binary(value), do: #{loop}(value, #{params})
      def maybe_#{alg}(value), do: value

    """
  end

  defp hash_loops() do
    ~S'''
      defp fnv1(<<>>, acc, _prime, _mask), do: acc

      defp fnv1(<<b, rest::binary>>, acc, prime, mask),
        do: fnv1(rest, Bitwise.bxor(Bitwise.band(acc * prime, mask), b), prime, mask)

      defp fnv1a(<<>>, acc, _prime, _mask), do: acc

      defp fnv1a(<<b, rest::binary>>, acc, prime, mask),
        do: fnv1a(rest, Bitwise.band(Bitwise.bxor(acc, b) * prime, mask), prime, mask)

    '''
  end
end
