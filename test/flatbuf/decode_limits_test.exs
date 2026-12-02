defmodule Flatbuf.DecodeLimitsTest do
  @moduledoc """
  Decode and verify are bounded by buffer size, not by what the buffer
  *describes*.

  FlatBuffers uoffsets only point forward, so a buffer cannot contain a
  cycle — but it can point at one subtree any number of times. A table
  whose vector holds two offsets to the same child, nested N levels
  deep, is a ~40·N byte buffer describing 2^N tables. `:max_depth`
  alone does not help (N stays small); the `:budget` does.

  Every case runs against both the multi-module and the single-module
  output of the same schema.
  """

  use ExUnit.Case, async: true

  alias Flatbuf.Test.CodegenCompiler

  @schema """
  namespace Limits;

  table Node {
    name: string (shared);
    children: [Node];
    next: Node;
    payload: [ubyte];
    labels: [string];
  }

  root_type Node;
  """

  # vtable slots of Limits.Node
  @children 6
  @next 8
  @payload 10

  CodegenCompiler.compile_source!(@schema, wire_module: Limits.Wire)
  CodegenCompiler.compile_source!(@schema, single_module: Limits.One)

  alias Limits.Node
  alias Limits.One
  alias Limits.Wire

  # A hang is the failure mode under test, so every call that is
  # supposed to fail fast runs under a deadline.
  @deadline 2_000

  defp fast(fun) do
    task = Task.async(fun)

    case Task.yield(task, @deadline) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> flunk("did not finish within #{@deadline} ms")
    end
  end

  # -- hand-built buffers ---------------------------------------------------

  defp table(b, fields) do
    b = Wire.start_table(b)

    fields
    |> Enum.sort(:desc)
    |> Enum.reduce(b, fn {slot, addr}, b -> Wire.add_field_offset(b, slot, addr) end)
    |> Wire.end_table()
  end

  defp finish(b, root), do: b |> Wire.finish(root) |> Wire.to_binary()

  # `depth` levels, each a table whose `children` vector points twice
  # at the single table one level down: 2^depth leaf visits.
  defp bomb(depth) do
    {b, leaf} = table(Wire.new_builder(), [])

    {b, root} =
      Enum.reduce(1..depth, {b, leaf}, fn _level, {b, child} ->
        {b, vec} = Wire.create_offset_vector(b, [child, child])
        table(b, [{@children, vec}])
      end)

    finish(b, root)
  end

  # A `next` chain `depth` tables long.
  defp chain(depth) do
    {b, leaf} = table(Wire.new_builder(), [])

    {b, root} =
      Enum.reduce(2..depth//1, {b, leaf}, fn _level, {b, child} ->
        table(b, [{@next, child}])
      end)

    finish(b, root)
  end

  # `fanout` offsets to ONE table carrying a `bytes`-long byte vector:
  # linear in tables, quadratic in decoded elements.
  defp wide(fanout, bytes) do
    b = Wire.new_builder()

    {b, payload} =
      Wire.create_scalar_vector(b, List.duplicate(7, bytes), 1, 1, &Wire.push_u8/2)

    {b, shared} = table(b, [{@payload, payload}])
    {b, vec} = Wire.create_offset_vector(b, List.duplicate(shared, fanout))
    {b, root} = table(b, [{@children, vec}])
    finish(b, root)
  end

  describe "shared-subtree bomb" do
    test "the crafted buffer is tiny" do
      assert byte_size(bomb(30)) < 1024
    end

    test "decode fails fast with a clean error" do
      bin = bomb(30)
      assert fast(fn -> Node.decode(bin) end) == {:error, :budget_exceeded}
      assert fast(fn -> One.decode_node(bin) end) == {:error, :budget_exceeded}
    end

    test "verify fails fast with a clean error and a path into the bomb" do
      bin = bomb(30)

      for verify <- [&Node.verify/1, &One.verify_node/1] do
        assert {:error, :budget_exceeded, path} = fast(fn -> verify.(bin) end)
        assert [:children, index | _] = path
        assert index in [0, 1]
      end
    end

    test "a larger buffer does not buy exponential work" do
      # The default budget grows with the buffer, so pad the bomb with a
      # megabyte of payload: still linear, still rejected, still fast.
      bin = bomb(40) <> :binary.copy(<<0>>, 1_000_000)
      assert fast(fn -> Node.decode(bin) end) == {:error, :budget_exceeded}
      assert {:error, :budget_exceeded, _} = fast(fn -> Node.verify(bin) end)
      assert fast(fn -> One.decode_node(bin) end) == {:error, :budget_exceeded}
      assert {:error, :budget_exceeded, _} = fast(fn -> One.verify_node(bin) end)
    end

    test "the budget can be raised explicitly" do
      # 2^10 leaves: ~2 k table visits at 8 bytes each, far over the
      # default (the buffer is < 1024 bytes, so the default is the
      # 1024 floor).
      bin = bomb(10)
      assert byte_size(bin) < 1024
      assert Node.decode(bin) == {:error, :budget_exceeded}
      assert {:error, :budget_exceeded, _} = Node.verify(bin)

      assert {:ok, %Node{children: [%Node{}, %Node{}]}} = Node.decode(bin, budget: 100_000)
      assert {:ok, %Node{}} = Node.decode(bin, budget: :infinity)
      assert :ok = Node.verify(bin, budget: 100_000)
      assert :ok = Node.verify(bin, budget: :infinity)

      assert {:ok, %{children: [%{}, %{}]}} = One.decode_node(bin, budget: 100_000)
      assert :ok = One.verify_node(bin, budget: :infinity)
    end

    test "size-prefixed entry points take the same options" do
      bin = bomb(10)
      prefixed = <<byte_size(bin)::little-32, bin::binary>>

      assert Node.decode_size_prefixed(prefixed) == {:error, :budget_exceeded}
      assert {:ok, %Node{}} = Node.decode_size_prefixed(prefixed, budget: :infinity)
      assert {:error, :budget_exceeded, _} = Node.verify_size_prefixed(prefixed)
      assert :ok = Node.verify_size_prefixed(prefixed, budget: :infinity)

      assert One.decode_size_prefixed_node(prefixed) == {:error, :budget_exceeded}
      assert {:ok, %{}} = One.decode_size_prefixed_node(prefixed, budget: :infinity)
      assert :ok = One.verify_size_prefixed_node(prefixed, budget: :infinity)
    end
  end

  describe "shared vector payloads" do
    test "many offsets to one table with a big scalar vector are charged per element" do
      # ~2000 offsets (8 KB) to one table with a 2000-byte vector:
      # a 10 KB buffer that decodes to 4 M list elements.
      bin = wide(2000, 2000)
      assert byte_size(bin) < 12_000
      assert fast(fn -> Node.decode(bin) end) == {:error, :budget_exceeded}
      assert fast(fn -> One.decode_node(bin) end) == {:error, :budget_exceeded}

      # The verifier checks a scalar vector in O(1), but 2000 visits to
      # one table still cost more than the buffer holds: each visit is
      # charged the table's 4 bytes on top of the 4-byte offset.
      assert {:error, :budget_exceeded, [:children, _]} = fast(fn -> Node.verify(bin) end)
      assert {:error, :budget_exceeded, [:children, _]} = fast(fn -> One.verify_node(bin) end)
      assert :ok = Node.verify(bin, budget: 2 * byte_size(bin))
      assert :ok = One.verify_node(bin, budget: 2 * byte_size(bin))
    end

    test "a claimed vector length far past the buffer is rejected without iterating" do
      {:ok, bin} = Node.encode(%{payload: [1, 2, 3, 4]})
      {pos, _len} = :binary.match(bin, <<4::little-32, 1, 2, 3, 4>>)
      head = binary_part(bin, 0, pos)
      tail = binary_part(bin, pos + 4, byte_size(bin) - pos - 4)
      huge = <<head::binary, 0xFFFFFFFF::little-32, tail::binary>>

      assert fast(fn -> Node.decode(huge) end) == {:error, :budget_exceeded}
      assert fast(fn -> One.decode_node(huge) end) == {:error, :budget_exceeded}
      assert {:error, {:out_of_bounds, _, _}, [:payload]} = Node.verify(huge)
    end
  end

  describe "depth" do
    test "decode enforces :max_depth (default 64)" do
      assert {:ok, %Node{}} = Node.decode(chain(64))
      assert Node.decode(chain(65)) == {:error, :depth_exceeded}
      assert {:ok, %Node{}} = Node.decode(chain(65), max_depth: 65)
      assert Node.decode(chain(5), max_depth: 4) == {:error, :depth_exceeded}

      assert {:ok, %{}} = One.decode_node(chain(64))
      assert One.decode_node(chain(65)) == {:error, :depth_exceeded}
      assert {:ok, %{}} = One.decode_node(chain(65), max_depth: 65)
    end

    test "verify and decode agree on where the depth limit is" do
      for depth <- [1, 2, 63, 64, 65, 100], max <- [1, 64, 100] do
        bin = chain(depth)
        opts = [max_depth: max]

        if depth <= max do
          assert :ok = Node.verify(bin, opts)
          assert {:ok, _} = Node.decode(bin, opts)
          assert :ok = One.verify_node(bin, opts)
          assert {:ok, _} = One.decode_node(bin, opts)
        else
          assert {:error, :depth_exceeded, _} = Node.verify(bin, opts)
          assert Node.decode(bin, opts) == {:error, :depth_exceeded}
          assert {:error, :depth_exceeded, _} = One.verify_node(bin, opts)
          assert One.decode_node(bin, opts) == {:error, :depth_exceeded}
        end
      end
    end
  end

  describe "legitimate buffers stay within the default budget" do
    test "our own encoder's output, including wide and deep values" do
      wide = %{
        name: "root",
        children: for(i <- 1..500, do: %{name: "n#{i}", payload: [rem(i, 256)]}),
        payload: Enum.map(1..5000, &rem(&1, 256)),
        labels: for(i <- 1..500, do: "label #{i}")
      }

      deep = Enum.reduce(1..60, %{name: "leaf"}, fn i, acc -> %{name: "d#{i}", next: acc} end)

      for value <- [%{}, wide, deep] do
        {:ok, bin} = Node.encode(value)
        assert :ok = Node.verify(bin)
        assert {:ok, decoded} = Node.decode(bin)
        assert :ok = One.verify_node(bin)
        assert {:ok, plain} = One.decode_node(bin)
        assert plain == Flatbuf.Test.SingleModule.plain(decoded)
      end
    end

    test "deduplicated vtables and shared strings" do
      # 300 same-shaped tables share one vtable; `name` is `(shared)`,
      # so 300 fields point at a single string.
      value = %{children: for(_ <- 1..300, do: %{name: "same", labels: ["a", "b"]})}
      {:ok, bin} = Node.encode(value)

      assert length(:binary.matches(bin, "same")) == 1
      assert :ok = Node.verify(bin)
      assert {:ok, %Node{children: children}} = Node.decode(bin)
      assert length(children) == 300
      assert Enum.all?(children, &(&1.name == "same"))

      assert :ok = One.verify_node(bin)
      assert {:ok, %{children: plain}} = One.decode_node(bin)
      assert length(plain) == 300
    end

    test "a modest DAG — one subtree referenced from several places" do
      b = Wire.new_builder()
      {b, name} = Wire.create_string(b, "shared")
      {b, labels} = Wire.create_offset_vector(b, [name, name, name])
      {b, shared} = table(b, [{4, name}, {12, labels}])
      {b, vec} = Wire.create_offset_vector(b, List.duplicate(shared, 8))
      {b, mid} = table(b, [{@children, vec}, {@next, shared}])
      {b, root} = table(b, [{@children, vec}, {@next, mid}])
      bin = finish(b, root)

      assert :ok = Node.verify(bin)
      assert {:ok, %Node{children: children, next: %Node{next: shared_node}}} = Node.decode(bin)
      assert length(children) == 8
      assert shared_node == hd(children)
      assert shared_node.labels == ["shared", "shared", "shared"]

      assert :ok = One.verify_node(bin)
      assert {:ok, %{children: [first | _]}} = One.decode_node(bin)
      assert first.name == "shared"
    end

    test "small buffers get a floor of 1024 so light sharing is never an issue" do
      # 2^5 leaves: 63 table visits and 62 vector elements, 500 bytes
      # of budget from a buffer a third that size. The floor admits
      # it; a budget of exactly the buffer size would not.
      bin = bomb(5)
      assert byte_size(bin) < 250

      assert {:ok, %Node{}} = Node.decode(bin)
      assert :ok = Node.verify(bin)
      assert {:ok, %{}} = One.decode_node(bin)
      assert :ok = One.verify_node(bin)

      assert Node.decode(bin, budget: byte_size(bin)) == {:error, :budget_exceeded}
      assert {:ok, _} = Node.decode(bin, budget: 500)
      assert Node.decode(bin, budget: 499) == {:error, :budget_exceeded}
    end

    test "a buffer that shares nothing costs at most its own size" do
      value = %{
        name: "root",
        children:
          for(_ <- 1..40, do: %{children: [%{}, %{payload: [1]}], labels: ["", "x"], next: %{}}),
        payload: Enum.to_list(0..255),
        labels: List.duplicate("", 50)
      }

      {:ok, bin} = Node.encode(value)
      size = byte_size(bin)

      # Deliberately no floor here: the budget is the buffer size.
      assert size > 1024
      assert {:ok, _} = Node.decode(bin, budget: size)
      assert :ok = Node.verify(bin, budget: size)
      assert {:ok, _} = One.decode_node(bin, budget: size)
      assert :ok = One.verify_node(bin, budget: size)
    end
  end

  describe "options" do
    test "an explicit budget is honored exactly" do
      # Root table (4) + 9 offsets (4 each) + 9 child tables (4 each).
      {:ok, bin} = Node.encode(%{children: for(_ <- 1..9, do: %{})})

      assert {:ok, _} = Node.decode(bin, budget: 76)
      assert Node.decode(bin, budget: 75) == {:error, :budget_exceeded}
      assert :ok = Node.verify(bin, budget: 76)
      assert {:error, :budget_exceeded, [:children, 8]} = Node.verify(bin, budget: 75)

      assert {:ok, _} = One.decode_node(bin, budget: 76)
      assert One.decode_node(bin, budget: 75) == {:error, :budget_exceeded}

      assert {:error, :budget_exceeded, [:children, 8]} =
               One.verify_node(bin, budget: 75)
    end

    test "invalid limits raise ArgumentError instead of being ignored" do
      {:ok, bin} = Node.encode(%{})

      for opts <- [[budget: -1], [budget: :lots], [max_depth: -1], [max_depth: :infinity]] do
        assert_raise ArgumentError, fn -> Node.decode(bin, opts) end
        assert_raise ArgumentError, fn -> Node.verify(bin, opts) end
        assert_raise ArgumentError, fn -> One.decode_node(bin, opts) end
        assert_raise ArgumentError, fn -> One.verify_node(bin, opts) end
      end
    end

    test "position-level readers apply the limits and raise when exceeded" do
      bin = bomb(30)
      pos = Wire.root_table_pos(bin)

      fast(fn ->
        assert_raise ArgumentError, ~r/budget_exceeded/, fn -> Node.decode_at(bin, pos) end

        assert_raise ArgumentError, ~r/budget_exceeded/, fn ->
          Node.decode_field_children(bin, pos)
        end
      end)

      small = bomb(3)
      pos = Wire.root_table_pos(small)
      assert %Node{children: [_, _]} = Node.decode_at(small, pos)
      assert [%Node{}, %Node{}] = Node.decode_field_children(small, pos)

      assert_raise ArgumentError, ~r/depth_exceeded/, fn ->
        Node.decode_at(small, pos, max_depth: 2)
      end
    end
  end
end
