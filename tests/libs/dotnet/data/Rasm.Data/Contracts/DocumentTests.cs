using NodaTime;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Contracts;

public abstract class DocumentTests {
    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task RecreatingADeletedDocumentCannotAuthorizeAnOldEditorEvenWithAFrozenClock() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        IO<Instant> now = IO.pure(Instant.FromUnixTimeSeconds(1));
        await using Store store = await address.Open(now).RunAsync(token);
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        Revision old = await store.Run(Document.Put("drafts", "page", 2, codec)).RunAsync(token);
        Precondition matching = new Precondition.Matching(old);
        Assert.True(await store.Run(Document.Delete("drafts", "page", matching)).RunAsync(token));
        Revision replacement = await store.Run(Document.Put("drafts", "page", 3, codec, new Precondition.Absent())).RunAsync(token);

        _ = await Expect.FailReasonAsync(store.Run(Document.Put("drafts", "page", 4, codec, matching)), DataReason.Conflict);
        _ = await Expect.FailReasonAsync(store.Run(Document.Delete("drafts", "page", matching)), DataReason.Conflict);
        Assert.Equal(replacement, Assert.Single(await store.Run(Document.List("drafts")).RunAsync(token)).Revision);
    }

    [Fact]
    public async Task ANewerSchemaSurvivesAnOlderReaderWithoutAttemptingToDecodeItsPayload() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        EncodedBytes future = new(CodecKind.MsgPack, new byte[] { 0x92, 0xc0, 0xc3 });
        _ = await store.Run(Document.Put("drafts", "page", future, schemaVersion: 2)).RunAsync(token);

        Stored<Either<EncodedBytes, int>> held = Assert.Single((await store.Run(Document.Get("drafts", "page", new StoreCodec<int>.MsgPack(), 1)).RunAsync(token)).ToSeq());
        EncodedBytes original = Assert.Single(held.Value.Swap().ToOption().ToSeq());
        Assert.Equal(future.Bytes.ToArray(), original.Bytes.ToArray());
        Assert.Equal(future.Bytes.Length, held.ByteCount);
        _ = await Expect.FailReasonAsync(store.Run(Document.Get("drafts", "page", new StoreCodec<int>.MsgPack(), 2)), DataReason.Unreadable);
    }

    [Fact]
    public async Task APageResumesStrictlyBeyondADeletedCursorWhileEarlierAndLaterKeysAreInserted() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        _ = await store.Run(toSeq(new[] { "p6", "q1", "p2", "p4", "p8" })
            .Traverse(key => Document.Put("drafts", key, 1, codec)).As()).RunAsync(token);
        Page page = new(Prefix: "p", Limit: 2);
        Seq<Stored<Unit>> first = await store.Run(Document.List("drafts", page)).RunAsync(token);
        Assert.Equal(Seq("p2", "p4"), first.Map(static row => row.Key));

        _ = await store.Run(Document.Delete("drafts", "p4")).RunAsync(token);
        _ = await store.Run(Document.Put("drafts", "p1", 1, codec)).RunAsync(token);
        _ = await store.Run(Document.Put("drafts", "p5", 1, codec)).RunAsync(token);
        Seq<Stored<Unit>> second = await store.Run(Document.List("drafts", page with { After = first[^1].Key })).RunAsync(token);
        Assert.Equal(Seq("p5", "p6"), second.Map(static row => row.Key));
        Seq<Stored<Unit>> last = await store.Run(Document.List("drafts", page with { After = second[^1].Key })).RunAsync(token);
        Assert.Equal(Seq("p8"), last.Map(static row => row.Key));
    }

    [Fact]
    public async Task AnEventVersionCannotActAsADocumentRevision() {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(store.Run(Document.Put("drafts", "a", 1, new StoreCodec<int>.MsgPack(), new Precondition.AtVersion(0))), DataReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(Document.Delete("drafts", "a", new Precondition.AtVersion(1))), DataReason.Unsupported);
    }
}

public abstract class ValueTests {
    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task ARepeatedClockTickCannotReviveAStaleCompareAndSwapEvenForIdenticalBytes() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        Revision before = await store.Run(KeyValue.Set("prices", "part", 2, codec)).RunAsync(token);
        Precondition stale = new Precondition.Matching(before);
        Revision after = await store.Run(KeyValue.Set("prices", "part", 2, codec, stale)).RunAsync(token);

        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Remove("prices", "part", stale)), DataReason.Conflict);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "part", 3, codec, stale)), DataReason.Conflict);
        Assert.Equal(after, Assert.Single((await store.Run(KeyValue.Get("prices", "part", codec)).RunAsync(token)).ToSeq()).Revision);
    }

    [Fact]
    public async Task ARejectedConditionalCreateNeverEntersTheKeyIndex() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        _ = await store.Run(KeyValue.Set("prices", "b", 1, codec)).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "a", 2, codec, new Precondition.Exists())), DataReason.NotFound);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "b", 2, codec, new Precondition.AtVersion(1))), DataReason.Unsupported);
        Assert.Equal(Seq("b"), await store.Run(KeyValue.Scan("prices", new Page(Limit: 1))).RunAsync(token));
    }
}
