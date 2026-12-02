defmodule Flatbuf.Test.PropSchemas do
  @moduledoc """
  Feature-rich inline schemas shared by the property-based suites
  (`Flatbuf.PropertyRoundtripTest`, `Flatbuf.SingleModuleTest`, …).

  None of them uses `(key)` — the encoder sorts keyed vectors, which
  the expected-value model in `Flatbuf.Test.ValueGen` does not mirror.
  """

  @doc """
  Kitchen-sink table: every scalar kind, defaults, optional scalars,
  strings, vectors of everything, enums (plain and bit_flags), structs,
  nested tables.
  """
  def sink do
    """
    namespace PropSink;

    enum Color : byte { Red = 1, Green = 2, Blue = 8 }

    enum Flags : ushort (bit_flags) { A, B, C, D }

    struct Vec3 {
      x: float;
      y: float;
      z: float;
    }

    table Item {
      label: string;
      qty: uint;
      active: bool = true;
    }

    table Everything {
      flag: bool;
      on: bool = true;
      i8v: byte;
      u8v: ubyte;
      i16v: short;
      u16v: ushort;
      i32v: int = 7;
      u32v: uint;
      i64v: long;
      u64v: ulong;
      f32v: float;
      f32d: float = 1.5;
      f64v: double;
      f64d: double = 2.5;
      opt_i: int = null;
      opt_b: bool = null;
      opt_f: float = null;
      name: string;
      bytes: [ubyte];
      nums: [int];
      longs: [long];
      bools: [bool];
      floats: [float];
      doubles: [double];
      strs: [string];
      color: Color = Green;
      colors: [Color];
      flags: Flags;
      pos: Vec3;
      positions: [Vec3];
      item: Item;
      items: [Item];
    }

    root_type Everything;
    """
  end

  @doc """
  Union-heavy: table / struct / string variants, single unions and
  vectors of unions.
  """
  def unions do
    """
    namespace PropUnion;

    struct Pt {
      x: short;
      y: short;
    }

    table Sword {
      dmg: short;
      name: string;
    }

    table Shield {
      hp: int;
      tags: [string];
    }

    union Gear { Sword, Shield, Pt, Words: string }

    table Cache {
      backup: [Gear];
    }

    table Holder {
      label: string;
      g1: Gear;
      g2: Gear;
      many: [Gear];
      cache: Cache;
    }

    root_type Holder;
    """
  end

  @doc """
  Struct/array-heavy: nested structs with fixed-size arrays of scalars,
  enums, and structs.
  """
  def structs do
    """
    namespace PropStruct;

    enum Axis : ubyte { X, Y, Z }

    struct Inner {
      a: int;
      b: byte;
      on: bool;
    }

    struct Mid {
      id: ushort;
      ax: Axis;
      ds: [double : 2];
      inners: [Inner : 2];
      axs: [Axis : 3];
    }

    struct Outer {
      tag: ulong;
      mids: [Mid : 2];
      d: double;
      bs: [byte : 5];
    }

    table Holder {
      label: string;
      o: Outer;
      inner: Inner;
      os: [Outer];
      mid: Mid;
    }

    root_type Holder;
    """
  end

  @doc """
  Monster-style schema for the suites that do not need the
  expected-value model: everything above in one place plus `(key)`,
  `(hash)`, `(required)`, `(deprecated)`, `(shared)`, a
  `file_identifier`, and a `file_extension`. (No recursive table: the
  value generators build their tree eagerly.)
  """
  def monster do
    """
    namespace PropMonster;

    enum Color : ubyte (bit_flags) { Red, Green, Blue }

    enum Race : byte { None = -1, Human = 0, Dwarf, Elf }

    struct Vec3 {
      x: float;
      y: float;
      z: float;
    }

    struct Ability {
      id: uint;
      distance: uint;
    }

    table Stat {
      id: string;
      val: long;
      count: ushort;
    }

    table Referrable {
      id: ulong (key);
      note: string (shared);
    }

    table Weapon {
      name: string;
      damage: short = 3;
    }

    table Tag {
      label: string (required);
    }

    union Equipment { Weapon, Stat, Vec3, Motto: string }

    table Monster {
      pos: Vec3;
      mana: short = 150;
      hp: short = 100;
      name: string;
      friendly: bool = false (deprecated);
      inventory: [ubyte];
      color: Color = Blue;
      race: Race = None;
      weapons: [Weapon];
      equipped: Equipment;
      extras: [Equipment];
      path: [Vec3];
      abilities: [Ability];
      tag: Tag;
      stats: Stat;
      maybe_i: int = null;
      maybe_f: double = null;
      maybe_b: bool = null;
      maybe_race: Race = null;
      name_hash: uint (hash: "fnv1a_32");
      refs: [Referrable];
      tags: [string];
      motto: string (shared);
    }

    root_type Monster;
    file_identifier "MONS";
    file_extension "mon";
    """
  end
end
