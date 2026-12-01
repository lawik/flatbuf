defmodule Flatbuf.EncodeContractTest do
  @moduledoc """
  `encode/1` and `encode_size_prefixed/1` honor their `@spec`: any
  malformed input map comes back as `{:error, reason}`, never a raise.
  Scalar/required problems carry precise tagged reasons (covered in
  `Flatbuf.ScalarValidationTest`); the structural mistakes here — a
  bad enum/flag/union variant, a non-binary string, a non-list vector
  — surface as `{:error, {:invalid_input, _}}`.
  """

  use ExUnit.Case, async: false

  alias Flatbuf.Test.CodegenCompiler

  @schema """
  namespace Enc;

  enum Color : ubyte { Red, Green, Blue }
  enum Perms : ubyte (bit_flags) { Read, Write, Exec }

  table A { x: int; }
  table B { y: int; }
  union U { A, B }

  table T {
    name: string;
    color: Color;
    perms: Perms;
    tags: [string];
    u: U;
  }

  root_type T;
  """

  CodegenCompiler.compile_source!(@schema, wire_module: Flatbuf.EncodeContractTest.Wire)

  test "a valid value still round-trips, including a bit_flags list" do
    value = %{
      name: "ok",
      color: :Green,
      perms: [:Read, :Write],
      tags: ["a", "b"],
      u: {:A, %{x: 7}}
    }

    assert {:ok, bin} = Enc.T.encode(value)
    assert {:ok, decoded} = Enc.T.decode(bin)
    assert decoded.color == :Green
    assert decoded.perms == [:Read, :Write]
    assert decoded.tags == ["a", "b"]
    assert {:A, %{x: 7}} = decoded.u
  end

  test "an unknown enum variant is a tagged error, not a raise" do
    assert {:error, {:invalid_input, _}} = Enc.T.encode(%{color: :Bogus})
  end

  test "an unknown bit_flags atom is rejected, not silently dropped" do
    # The whole point: a typo'd flag used to vanish (value/1 returned 0
    # for it), silently corrupting the buffer. It must error instead.
    assert {:error, {:invalid_input, _}} = Enc.T.encode(%{perms: [:Read, :Bogus]})
  end

  test "a non-binary string field is a tagged error" do
    assert {:error, {:invalid_input, _}} = Enc.T.encode(%{name: 123})
  end

  test "a non-list where a vector is expected is a tagged error" do
    assert {:error, {:invalid_input, _}} = Enc.T.encode(%{tags: "not a list"})
  end

  test "an unknown union variant is a tagged error" do
    assert {:error, {:invalid_input, _}} = Enc.T.encode(%{u: {:Bogus, %{x: 1}}})
  end

  test "encode_size_prefixed honors the same contract" do
    assert {:error, {:invalid_input, _}} = Enc.T.encode_size_prefixed(%{color: :Bogus})
  end
end
