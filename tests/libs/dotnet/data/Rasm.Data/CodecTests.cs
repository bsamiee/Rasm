using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using CsCheck;
using Nerdbank.MessagePack;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests;

public sealed class CodecTests {
    private enum Wide : ulong {
        Top = 1UL << 63,
    }

    private sealed record Flagged(Wide Mask);

    public static TheoryData<StoreCodec<int>, byte[]> TwoRecords
        => new() {
            { StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())), "1 2"u8.ToArray() },
            { new StoreCodec<int>.MsgPack(), [1, 2] },
            { new StoreCodec<int>.Cbor(static (writer, value) => { writer.WriteInt32(value); return unit; }, static reader => reader.ReadInt32()), [1, 2] },
        };

    [Theory]
    [MemberData(nameof(TwoRecords), DisableDiscoveryEnumeration = true)]
    public void ASecondRootValueIsUnreadableEvenWhenTheFirstIsValid(StoreCodec<int> codec, byte[] records)
        => _ = Expect.FailedReason(codec.Decode(new EncodedBytes(codec.Kind, records)), DataReason.Unreadable);

    [Fact]
    public void AValidPayloadWithTheWrongCodecIsNeverReinterpreted()
        => _ = Expect.FailedReason(new StoreCodec<int>.MsgPack().Decode(new EncodedBytes(CodecKind.Json, "1"u8.ToArray())), DataReason.Unreadable);

    public static TheoryData<byte[], Option<Option<int>>> Patches
        => new() {
            { [0x90], None },
            { [0x91, 0x90], Some(Option<int>.None) },
            { [0x91, 0x91, 0x00], Some(Some(0)) },
        };

    [Theory]
    [MemberData(nameof(Patches), DisableDiscoveryEnumeration = true)]
    public void NoChangeClearingAndSettingZeroHaveDistinctMessagePackEncodings(byte[] bytes, Option<Option<int>> patch) {
        StoreCodec<Option<Option<int>>> codec = new StoreCodec<Option<Option<int>>>.MsgPack();
        Assert.Equal(patch, codec.Decode(new EncodedBytes(CodecKind.MsgPack, bytes)).ThrowIfFail());
        Assert.Equal(bytes, codec.Encode(patch).ThrowIfFail().Bytes.ToArray());
    }

    [Fact]
    public void ASecondOptionElementCannotSilentlyReplaceTheFirst()
        => _ = Expect.FailedReason(new StoreCodec<Option<int>>.MsgPack().Decode(
            new EncodedBytes(CodecKind.MsgPack, new byte[] { 0x92, 1, 2 })), DataReason.Unreadable);

    [Fact]
    public void NilCannotMasqueradeAsAValidReference()
        => _ = Expect.FailedReason(new StoreCodec<string>.MsgPack().Decode(new EncodedBytes(CodecKind.MsgPack, new byte[] { 0xc0 })), DataReason.Unreadable);

    [Fact]
    public void AnOptionContainingNilCannotBecomeAnAbsentValue()
        => _ = Expect.FailedReason(new StoreCodec<Option<string>>.MsgPack().Decode(
            new EncodedBytes(CodecKind.MsgPack, new byte[] { 0x91, 0xc0 })), DataReason.Unreadable);

    [Theory]
    [InlineData("[]")]
    [InlineData("[null,1]")]
    public void MalformedJsonPatchesCannotBeSilentlyAppliedAsClearOrNoChange(string patch) {
        StoreCodec<Option<Option<int>>> codec = StoreCodec.Json<Option<Option<int>>>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
        _ = Expect.FailedReason(codec.Decode(new EncodedBytes(CodecKind.Json, System.Text.Encoding.UTF8.GetBytes(patch))), DataReason.Unreadable);
    }

    [Fact]
    public void PersistedRevisionKeysCannotBypassDomainValidation()
        => _ = Expect.FailedReason(new StoreCodec<Revision>.MsgPack().Decode(new EncodedBytes(CodecKind.MsgPack, new byte[] { 0xa1, 0x20 })), DataReason.Unreadable);

    [Fact]
    public void MessagePackInstantsKeepSubTickOffsetsOnBothSidesOfTheEpoch()
        => Gen.Long[-1000000000000000L, 1000000000000000L].Select(Gen.Int[1, 99]).Sample(static (ticks, offset) => {
            Instant whole = Instant.FromDateTimeOffset(DateTimeOffset.UnixEpoch.AddTicks(ticks));
            EncodedBytes bytes = new StoreCodec<Instant>.MsgPack().Encode(whole + NodaTime.Duration.FromNanoseconds(offset)).ThrowIfFail();
            MessagePackReader reader = new(bytes.Bytes);
            Assert.Equal(100 * ticks + offset, reader.ReadInt64());
            Assert.True(reader.End);
        });

    [Fact]
    public void TheLastNanosecondOfTheCalendarAndItsNegativeOffsetDoNotWrapAtInt64() {
        Int128 untilEnd = ((Int128)DateTime.MaxValue.Ticks - DateTime.UnixEpoch.Ticks + 1) * 100 - 1;
        StoreCodec<Int128> scalar = new StoreCodec<Int128>.MsgPack();
        StoreCodec<Instant> date = new StoreCodec<Instant>.MsgPack();
        StoreCodec<NodaTime.Duration> span = new StoreCodec<NodaTime.Duration>.MsgPack();
        Assert.Equal(untilEnd, scalar.Decode(date.Encode(Instant.MaxValue).ThrowIfFail()).ThrowIfFail());
        Assert.Equal(NodaConstants.UnixEpoch, Instant.MaxValue + span.Decode(scalar.Encode(-untilEnd).ThrowIfFail()).ThrowIfFail());
    }

    [Fact]
    public void AMessagePackDateComesBackInTheCalendarItWasWrittenIn() {
        LocalDate julian = new(1969, 12, 19, CalendarSystem.Julian);
        StoreCodec<LocalDate> codec = new StoreCodec<LocalDate>.MsgPack();
        Assert.Equal(julian, codec.Decode(codec.Encode(julian).ThrowIfFail()).ThrowIfFail());
    }

    [Fact]
    public void AnUnsignedChoiceAboveTheSignedRangeKeepsItsExactOrdinal()
        => Assert.Equal(9_223_372_036_854_775_808m, Assert.IsType<FilterValue.Choice>(
            Assert.IsType<Filter<Flagged>.Compare>(Filter.Compare(static (Flagged row) => row.Mask, Wide.Top)).Value).Ordinal);

    [Fact]
    public void AnIndexCountedFromTheEndCannotTurnIntoAnAbsolutePosition()
        => Gen.Int[1, 4096].Select(Gen.Int[1, 4096]).Sample(static (left, right) => {
            StoreCodec<System.Range> codec = new StoreCodec<System.Range>.MsgPack();
            EncodedBytes encoded = codec.Encode(left..^right).ThrowIfFail();
            System.Range slice = codec.Decode(encoded).ThrowIfFail();
            Assert.Equal((left, 3), slice.GetOffsetAndLength(left + right + 3));
            Assert.Equal((left, 7), slice.GetOffsetAndLength(left + right + 7));
        });
}

public sealed class MergeTests {
    private sealed record Line(int Id, [property: JsonPropertyName("cost/ea~")] int Price);
    private sealed record Order(Line[] Lines);

    private static readonly JsonTypeInfo<Order> s_info = StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()).GetTypeInfo<Order>();
    private static readonly KeyRule<Order> s_lines = KeyRule.Of<Order, Line, int>(static order => order.Lines, static line => line.Id);

    [Fact]
    public void RemovingOneLineAndReplacingItsNeighborNeverResurrectsAnEarlierDeletion()
        => Gen.Const(static () => (Atom(new Order([])), Atom(ImmutableDictionary<int, int>.Empty)))
            .SampleModelBased(
                Gen.Int[0, 3].Select(Gen.Int).Operation<Atom<Order>, Atom<ImmutableDictionary<int, int>>>(
                    static (actual, edit) => actual.Swap(ancestor => {
                        (int remove, int price) = edit;
                        Line replacement = new(remove ^ 1, price);
                        Order local = new([.. ancestor.Lines.Where(row => row.Id != remove)]);
                        Order remote = new([replacement, .. ancestor.Lines.Where(row => row.Id != replacement.Id)]);
                        MergeOutcome<Order> outcome = Document.Merge(ancestor, local, remote, s_info, [s_lines]).ThrowIfFail();
                        return Assert.IsType<MergeOutcome<Order>.Merged>(outcome).Value;
                    }),
                    static (model, edit) => model.Swap(lines => lines.Remove(edit.Item1).SetItem(edit.Item1 ^ 1, edit.Item2))),
                equal: static (actual, model) => actual.Value.Lines.OrderBy(static row => row.Id)
                    .SequenceEqual(model.Value.OrderBy(static pair => pair.Key).Select(static pair => new Line(pair.Key, pair.Value))));

    [Fact]
    public void AReorderAndAnIndependentEditFollowTheSameIdentityRegardlessOfWhichSideMoved()
        => Gen.Int.Array[2, 24].Select(Gen.Bool).Sample(static (prices, swapped) => {
            Order ancestor = new([.. prices.Select(static (price, id) => new Line(id, price))]);
            Order moved = new([.. ancestor.Lines.Reverse()]);
            Order edited = new([ancestor.Lines[0] with { Price = ~prices[0] }, .. ancestor.Lines.Skip(1)]);
            MergeOutcome<Order> result = Document.Merge(ancestor, swapped ? edited : moved, swapped ? moved : edited, s_info, [s_lines]).ThrowIfFail();
            Assert.Equal(edited.Lines.Reverse(), Assert.IsType<MergeOutcome<Order>.Merged>(result).Value.Lines);
        });

    [Fact]
    public void ADeletionConflictsWithAnEditWhileUnrelatedAdditionsSurviveInTheDraft() {
        Order original = new([new(1, 8), new(2, 9)]);
        Order local = new([new(2, 9)]);
        Order remote = new([new(1, 11), new(2, 9), new(3, 10)]);
        MergeOutcome<Order>.Conflicted conflict = Assert.IsType<MergeOutcome<Order>.Conflicted>(
            Document.Merge(original, local, remote, s_info, [s_lines]).ThrowIfFail());

        Assert.Equal(new[] { new Line(2, 9), new Line(3, 10) }, conflict.Draft.Lines);
        (string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote) difference = Assert.Single(conflict.Conflicts);
        Assert.Equal($"/{nameof(Order.Lines)}/1", difference.Pointer);
        Assert.Equal(None, difference.Local);
        Assert.Equal(original.Lines[0], JsonSerializer.Deserialize<Line>(Assert.Single(difference.Base.ToSeq())));
        Assert.Equal(remote.Lines[0], JsonSerializer.Deserialize<Line>(Assert.Single(difference.Remote.ToSeq())));
    }

    [Fact]
    public void DivergentEditsKeepTheLocalDraftAndIdentifyEverySideAtTheEscapedKeyedPointer() {
        MergeOutcome<Order> result = Document.Merge(new Order([new(7, 10)]), new Order([new(7, 13)]), new Order([new(7, 8)]), s_info, [s_lines]).ThrowIfFail();
        MergeOutcome<Order>.Conflicted conflict = Assert.IsType<MergeOutcome<Order>.Conflicted>(result);
        Assert.Equal(new Line(7, 13), Assert.Single(conflict.Draft.Lines));
        Assert.Equal(($"/{nameof(Order.Lines)}/7/cost~1ea~0", Some("10"), Some("13"), Some("8")), Assert.Single(conflict.Conflicts));
    }
}
