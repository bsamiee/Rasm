using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using CsCheck;
using NodaTime;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests;

public sealed class CodecTests {
    public static TheoryData<StoreCodec<int>, byte[]> TwoRecords => new() {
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

    [Fact]
    public void MessagePackPreservesTheDifferenceBetweenNoChangeClearingAndSettingZero() {
        StoreCodec<Option<Option<int>>> codec = new StoreCodec<Option<Option<int>>>.MsgPack();
        Assert.Equal(None, codec.Decode(new EncodedBytes(CodecKind.MsgPack, new byte[] { 0x90 })).ThrowIfFail());
        Assert.Equal(Some(Option<int>.None), codec.Decode(new EncodedBytes(CodecKind.MsgPack, new byte[] { 0x91, 0x90 })).ThrowIfFail());
        Assert.Equal(Some(Some(0)), codec.Decode(new EncodedBytes(CodecKind.MsgPack, new byte[] { 0x91, 0x91, 0 })).ThrowIfFail());
        _ = Expect.FailedReason(codec.Decode(new EncodedBytes(CodecKind.MsgPack, new byte[] { 0x92, 0x90, 0x90 })), DataReason.Unreadable);
    }

    [Fact]
    public void PersistedRevisionKeysCannotBypassDomainValidation()
        => _ = Expect.FailedReason(new StoreCodec<Revision>.MsgPack().Decode(new EncodedBytes(CodecKind.MsgPack, new byte[] { 0xa1, 0x20 })), DataReason.Unreadable);

    [Fact]
    public void MessagePackInstantsUseSignedTicksOnBothSidesOfTheUnixEpoch()
        => Gen.Long[-1000000000000000L, 1000000000000000L].Sample(ticks => {
            EncodedBytes bytes = new StoreCodec<Instant>.MsgPack().Encode(Instant.FromDateTimeOffset(DateTimeOffset.UnixEpoch.AddTicks(ticks))).ThrowIfFail();
            Assert.Equal(ticks, new StoreCodec<long>.MsgPack().Decode(bytes).ThrowIfFail());
        });
}

public sealed class MergeTests {
    public sealed record Line(int Id, [property: JsonPropertyName("cost/ea~")] int Price);
    public sealed record Order(Line[] Lines);

    private static readonly JsonTypeInfo<Order> s_info = (JsonTypeInfo<Order>)StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()).GetTypeInfo(typeof(Order));
    private static readonly KeyRule<Order> s_lines = KeyRule.Of<Order, Line, int>(order => order.Lines, line => line.Id);

    [Fact]
    public void AReorderAndAnIndependentEditFollowTheSameIdentityRegardlessOfWhichSideMoved()
        => Gen.Select(Gen.Int.Array[2, 24], Gen.Bool).Sample((prices, swapped) => {
            Order ancestor = new(prices.Select(static (price, id) => new Line(id, price)).ToArray());
            Order moved = new(ancestor.Lines.Reverse().ToArray());
            Order edited = new([ancestor.Lines[0] with { Price = ~prices[0] }, .. ancestor.Lines.Skip(1)]);
            MergeOutcome<Order> result = Document.Merge(ancestor, swapped ? edited : moved, swapped ? moved : edited, s_info, [s_lines]).ThrowIfFail();
            Assert.Equal(edited.Lines.Reverse(), Assert.IsType<MergeOutcome<Order>.Merged>(result).Value.Lines);
        });

    [Fact]
    public void DivergentEditsKeepTheLocalDraftAndIdentifyEverySideAtTheEscapedKeyedPointer() {
        MergeOutcome<Order> result = Document.Merge(new Order([new(7, 10)]), new Order([new(7, 13)]), new Order([new(7, 8)]), s_info, [s_lines]).ThrowIfFail();
        MergeOutcome<Order>.Conflicted conflict = Assert.IsType<MergeOutcome<Order>.Conflicted>(result);
        Assert.Equal(new Line(7, 13), Assert.Single(conflict.Draft.Lines));
        Assert.Equal(("/Lines/7/cost~1ea~0", Some("10"), Some("13"), Some("8")), Assert.Single(conflict.Conflicts));
    }
}
