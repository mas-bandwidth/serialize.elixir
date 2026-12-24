defmodule Serialize.IntRelativeTest do
  use ExUnit.Case, async: true

  alias Serialize.{MeasureStream, ReadStream, WriteStream}

  defp round_trip(previous, current) do
    {:ok, writer, ^current} =
      Serialize.serialize_int_relative(WriteStream.new(), previous, current)

    writer = WriteStream.flush(writer)
    reader = ReadStream.new(WriteStream.data(writer))
    {:ok, reader, decoded} = Serialize.serialize_int_relative(reader, previous, nil)
    {decoded, Serialize.bits_processed(writer), Serialize.bits_processed(reader)}
  end

  test "every tier boundary round-trips at its exact cost" do
    # {difference, total wire bits}: flags plus payload per the ladder
    cases = [
      {1, 1},
      {2, 2 + 2},
      {5, 2 + 2},
      {6, 3 + 4},
      {21, 3 + 4},
      {22, 4 + 8},
      {277, 4 + 8},
      {278, 5 + 12},
      {2000, 5 + 12},
      {4373, 5 + 12},
      {4374, 6 + 16},
      {69_909, 6 + 16},
      {69_910, 6 + 32},
      {1_000_000_000, 6 + 32}
    ]

    for {difference, bits} <- cases do
      previous = 100
      current = previous + difference
      {decoded, written, read} = round_trip(previous, current)
      assert decoded == current, "difference #{difference}"
      assert written == bits, "difference #{difference}: wrote #{written} bits, expected #{bits}"
      assert read == bits
    end
  end

  # six zero flags, then `current` as 32 raw bits: the absolute tier
  defp absolute_tier(current) do
    writer = WriteStream.new()
    {:ok, writer, _} = Serialize.serialize_bits(writer, 0, 6)
    {:ok, writer, _} = Serialize.serialize_bits(writer, current, 32)
    WriteStream.data(WriteStream.flush(writer))
  end

  defp read_relative(data, previous) do
    case Serialize.serialize_int_relative(ReadStream.new(data), previous, nil) do
      {:ok, _reader, current} -> {:ok, current}
      {:error, reader} -> {:error, Serialize.refusal(reader)}
    end
  end

  test "the final tier transmits current itself and the reader enforces the ordering" do
    # a stream carrying six zero flags then a 32-bit current <= previous
    # must refuse: the absolute form carries no ordering guarantee
    data = absolute_tier(100_000)

    assert read_relative(data, 100_000) == {:error, :value_out_of_range}
    assert read_relative(data, 100_001) == {:error, :value_out_of_range}
    assert read_relative(data, 100_000 - 69_910) == {:ok, 100_000}
  end

  test "the absolute tier is canonical: a difference a bounded tier carries is refused" do
    data = absolute_tier(100_000)

    # the last bounded difference, and the smallest one: second encodings
    assert read_relative(data, 100_000 - 69_909) == {:error, :non_canonical}
    assert read_relative(data, 99_999) == {:error, :non_canonical}

    # the domain comes first: a current past it is out of range whatever
    # its difference, and the difference is taken on integers that cannot
    # wrap
    assert read_relative(absolute_tier(0x80000000), 0x7FFFFFFF) == {:error, :value_out_of_range}
    assert read_relative(absolute_tier(0xFFFFFFFF), 0x7FFFFFFF) == {:error, :value_out_of_range}

    # and the writer never produces the second encoding: a difference of
    # 69909 takes the bounded tier, 69910 the absolute one
    {:ok, writer, _} = Serialize.serialize_int_relative(WriteStream.new(), 0, 69_909)
    assert Serialize.bits_processed(writer) == 6 + 16
    {:ok, writer, _} = Serialize.serialize_int_relative(WriteStream.new(), 0, 69_910)
    assert WriteStream.data(WriteStream.flush(writer)) == absolute_tier(69_910)
  end

  test "every difference to the first absolute one costs exactly its tier's width" do
    # STANDARD.md "int_relative": each bounded tier holds exactly a power of
    # two values, so its payload wastes no bit. One value too many in any tier
    # costs that tier a bit (format 2.0 did, in all five), and one too few
    # moves its neighbour, so either goes red here.
    tiers = [
      {1..1, 1},
      {2..5, 4},
      {6..21, 7},
      {22..277, 12},
      {278..4373, 17},
      {4374..69_909, 22},
      {69_910..69_910, 38}
    ]

    previous = 1000

    for {differences, bits} <- tiers, difference <- differences do
      current = previous + difference
      {decoded, written, read} = round_trip(previous, current)

      {:ok, measure, _} =
        Serialize.serialize_int_relative(MeasureStream.new(), previous, current)

      assert {difference, decoded, written, read, Serialize.bits_processed(measure)} ==
               {difference, current, bits, bits, bits}
    end
  end

  test "a tier's payload with every bit set is its last difference" do
    # each bounded tier fills its payload width, so no payload pattern is
    # refused for its own value: {flags, payload bits, last difference}
    for {flags, bits, last} <- [
          {2, 2, 5},
          {3, 4, 21},
          {4, 8, 277},
          {5, 12, 4373},
          {6, 16, 69_909}
        ] do
      writer = WriteStream.new()
      # the flags: zeros, then this tier's one
      {:ok, writer, _} = Serialize.serialize_bits(writer, 2 ** (flags - 1), flags)
      {:ok, writer, _} = Serialize.serialize_bits(writer, 2 ** bits - 1, bits)
      data = WriteStream.data(WriteStream.flush(writer))
      assert read_relative(data, 100) == {:ok, 100 + last}
    end
  end

  test "truncated streams refuse at every stage of the ladder" do
    assert read_relative(<<>>, 100) == {:error, :past_end}

    # six zero flags then nothing: the 32-bit read refuses
    writer = WriteStream.new()
    {:ok, writer, _} = Serialize.serialize_bits(writer, 0, 6)
    data = WriteStream.data(WriteStream.flush(writer))
    assert read_relative(data, 100) == {:error, :past_end}
  end

  test "the semantics are pinned: positive only, strictly increasing, no wrapping" do
    assert_raise ArgumentError, fn ->
      Serialize.serialize_int_relative(WriteStream.new(), 100, 100)
    end

    assert_raise ArgumentError, fn ->
      Serialize.serialize_int_relative(WriteStream.new(), 100, 99)
    end
  end

  test "the domain is 0 to 2^31 - 1, and it is the operation's, not the caller's" do
    # both ends of the domain are writable
    assert {:ok, _, 0x7FFFFFFF} =
             Serialize.serialize_int_relative(WriteStream.new(), 0x7FFFFFFE, 0x7FFFFFFF)

    # `previous` is caller state and never arrives off the wire, so one
    # outside the domain is caller error, raising on write — a
    # 64-bit or unsigned 2^31 is caller error exactly as a negative one is
    assert_raise ArgumentError, fn ->
      Serialize.serialize_int_relative(WriteStream.new(), -1, 5)
    end

    assert_raise ArgumentError, fn ->
      Serialize.serialize_int_relative(WriteStream.new(), 0x8000_0000, 0x8000_0001)
    end

    # `current` past the top of the domain is caller error too
    assert_raise ArgumentError, fn ->
      Serialize.serialize_int_relative(WriteStream.new(), 0x7FFFFFFF, 0x8000_0000)
    end
  end

  test "a reconstruction leaving the domain refuses in every tier" do
    # the corpus (conformance/int_relative.txt) is the authority on these
    # bytes and pins an accept twin one step inside the domain for each;
    # this states the rule in the suite's own terms, tier by tier
    for {bytes, previous} <- [
          {<<0x01>>, 0x7FFFFFFF},
          {<<0x02>>, 0x7FFFFFFF},
          {<<0x04>>, 0x7FFFFFFF},
          {<<0x08, 0x00>>, 0x7FFFFFFF},
          {<<0x10, 0x00, 0x00>>, 0x7FFFFFFF},
          {<<0x20, 0x00, 0x00>>, 0x7FFFFFFF},
          # the absolute tier's 32 raw bits are unsigned: the top bit set
          # is outside the domain, not a negative value
          {<<0x00, 0x00, 0x00, 0x00, 0x20>>, 100}
        ] do
      assert read_relative(bytes, previous) == {:error, :value_out_of_range},
             "expected a refusal for #{inspect(bytes)} after #{previous}"
    end
  end

  test "measure charges the write path's exact ladder cost" do
    measure = MeasureStream.new()
    {:ok, measure, _} = Serialize.serialize_int_relative(measure, 100, 101)
    assert Serialize.bits_processed(measure) == 1
    {:ok, measure, _} = Serialize.serialize_int_relative(measure, 100, 2100)
    assert Serialize.bits_processed(measure) == 1 + 17
  end
end
