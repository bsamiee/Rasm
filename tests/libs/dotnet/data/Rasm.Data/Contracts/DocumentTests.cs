using NodaTime;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Contracts;

public abstract class ListingTests(Func<string, Operation<Unit>> insert, Func<string, Operation<bool>> remove, Func<Page, Operation<Seq<string>>> list) {
    protected static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    protected static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));
    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task PagingSurvivesADeletedCursorAndWritesOnBothSidesOfIt() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Seq("p6", "p2", "p4", "o1", "p8", "q1").Traverse(insert).As()).RunAsync(token);
        Page page = new(Prefix: "p", Limit: 2);
        Seq<string> first = await store.Run(list(page)).RunAsync(token);
        Assert.Equal(Seq("p2", "p4"), first);
        Assert.True(await store.Run(remove(first[^1])).RunAsync(token));
        _ = await store.Run(Seq("p1", "p5").Traverse(insert).As()).RunAsync(token);

        Seq<string> second = await store.Run(list(page with { After = first[^1] })).RunAsync(token);
        Assert.Equal(Seq("p5", "p6"), second);
        Assert.Equal(Seq("p8"), await store.Run(list(page with { After = second[^1] })).RunAsync(token));
        Assert.Empty(await store.Run(list(page with { After = "p8" })).RunAsync(token));
    }

    [Fact]
    public async Task AZeroPageSizeCannotBecomeAnUnboundedRead() {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(list(new Page(Limit: 0))), DataReason.Invalid);
    }
}

public abstract class DocumentTests() : ListingTests(
    static key => Document.Put("drafts", key, 1, s_number).Map(static _ => unit),
    static key => Document.Delete("drafts", key),
    static page => Document.List("drafts", page).Map(static rows => rows.Map(static row => row.Key))) {
    [Fact]
    public async Task TwoEditorsOfOneRevisionCannotBothCommitOrMixTheirPayloads() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        ExecutionPolicy policy = new(Retry: Some<Schedule>(Schedule.recurs(1)));
        await using Store first = await address.Open(Now, policy).RunAsync(token);
        await using Store second = await address.Open(Now, policy).RunAsync(token);
        Revision prior = await first.Run(Document.Put("drafts", "page", 0, s_number)).RunAsync(token);
        async Task<(int Value, Fin<Revision> Result)> EditAsync(Store writer, int value)
            => (value, await Expect.RunSafeAsync(writer.Run(Document.Put("drafts", "page", value, s_number, new Precondition.Matching(prior)))));
        var results = await Fixtures.TogetherAsync(() => EditAsync(first, -1), () => EditAsync(second, 65536));
        var winner = Assert.Single(results, static result => result.Result.IsSucc);
        _ = Expect.FailedReason(Assert.Single(results, static result => result.Result.IsFail).Result, DataReason.Conflict);

        await using Store reader = await address.Open(Now).RunAsync(token);
        Stored<Either<EncodedBytes, int>> row = Assert.Single((await reader.Run(Document.Get("drafts", "page", s_number)).RunAsync(token)).ToSeq());
        Assert.Equal((winner.Result.ThrowIfFail(), winner.Value), (row.Revision, Assert.Single(row.Value.ToOption().ToSeq())));
    }

    [Fact]
    public async Task RecreatingADeletedDocumentCannotAuthorizeAnOldEditorEvenWithAFrozenClock() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Revision old = await store.Run(Document.Put("drafts", "page", 2, s_number)).RunAsync(token);
        Precondition matching = new Precondition.Matching(old);
        Assert.True(await store.Run(Document.Delete("drafts", "page", matching)).RunAsync(token));
        Revision replacement = await store.Run(Document.Put("drafts", "page", 3, s_number, new Precondition.Absent())).RunAsync(token);

        _ = await Expect.FailReasonAsync(store.Run(Document.Put("drafts", "page", 4, s_number, matching)), DataReason.Conflict);
        _ = await Expect.FailReasonAsync(store.Run(Document.Delete("drafts", "page", matching)), DataReason.Conflict);
        Stored<Either<EncodedBytes, int>> current = Assert.Single((await store.Run(Document.Get("drafts", "page", s_number)).RunAsync(token)).ToSeq());
        Assert.Equal((replacement, Some(3)), (current.Revision, current.Value.ToOption()));
    }

    [Fact]
    public async Task ANewerSchemaSurvivesAnOlderReaderWithoutAttemptingToDecodeItsPayload() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        EncodedBytes future = new(CodecKind.MsgPack, new byte[] { 0x92, 0xc0, 0xc3 });
        _ = await store.Run(Document.Put("drafts", "page", future, schemaVersion: 2)).RunAsync(token);

        Stored<Either<EncodedBytes, int>> held = Assert.Single((await store.Run(Document.Get("drafts", "page", s_number, 1)).RunAsync(token)).ToSeq());
        EncodedBytes original = Assert.Single(held.Value.Swap().ToOption().ToSeq());
        Assert.Equal(future.Bytes.ToArray(), original.Bytes.ToArray());
        Assert.Equal(future.Bytes.Length, held.ByteCount);
        _ = await Expect.FailReasonAsync(store.Run(Document.Get("drafts", "page", s_number, 2)), DataReason.Unreadable);
    }

    [Fact]
    public async Task AFailedCreateCannotReplaceTheCurrentSchemaOrGrantNewWriteRights() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Revision revision = await store.Run(Document.Put("drafts", "page", 7, s_number, schemaVersion: 1)).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Document.Put("drafts", "page", 9, s_number, new Precondition.Absent(), 2)), DataReason.Taken);
        Stored<Either<EncodedBytes, int>> row = Assert.Single((await store.Run(Document.Get("drafts", "page", s_number)).RunAsync(token)).ToSeq());
        Assert.Equal((revision, Some(1), Some(7)), (row.Revision, row.SchemaVersion, row.Value.ToOption()));
    }

    [Fact]
    public async Task AnEventVersionIsRejectedBeforePlanningAnyDocumentMutation() {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        Precondition version = new Precondition.AtVersion(0);
        _ = Expect.FailedReason(store.Check(Document.Put("drafts", "a", 1, s_number, version)), DataReason.Unsupported);
        _ = Expect.FailedReason(store.Check(Document.Put("drafts", "a", new EncodedBytes(CodecKind.MsgPack, new byte[] { 1 }), version)), DataReason.Unsupported);
        _ = Expect.FailedReason(store.Check(Document.Delete("drafts", "a", version)), DataReason.Unsupported);
    }
}

public abstract class ValueTests() : ListingTests(
    static key => KeyValue.Set("prices", key, 1, s_number).Map(static _ => unit),
    static key => KeyValue.Remove("prices", key),
    static page => KeyValue.Scan("prices", page)) {
    [Fact]
    public async Task TheLargestUnicodeScalarAfterAPrefixIsStillInsideThePage() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        string last = "p\U0010FFFFx";
        _ = await store.Run(Seq("p", last, "q").Traverse(key => KeyValue.Set("prices", key, 1, s_number)).As()).RunAsync(token);
        Assert.Equal(last, Assert.Single(await store.Run(KeyValue.Scan("prices", new Page("p", "p"))).RunAsync(token)));
    }

    [Fact]
    public async Task ARepeatedClockTickCannotReviveAStaleCompareAndSwapEvenForIdenticalBytes() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Revision before = await store.Run(KeyValue.Set("prices", "part", 2, s_number)).RunAsync(token);
        Precondition stale = new Precondition.Matching(before);
        Revision after = await store.Run(KeyValue.Set("prices", "part", 2, s_number, stale)).RunAsync(token);

        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Remove("prices", "part", stale)), DataReason.Conflict);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "part", 3, s_number, stale)), DataReason.Conflict);
        Assert.Equal((2, after), Assert.Single((await store.Run(KeyValue.Get("prices", "part", s_number)).RunAsync(token)).ToSeq()));
    }

    [Fact]
    public async Task MissingAndOccupiedKeysRefuseOppositeConditionsWithoutChangingTheIndex() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Revision live = await store.Run(KeyValue.Set("prices", "b", 1, s_number)).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "a", 2, s_number, new Precondition.Exists())), DataReason.NotFound);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "b", 3, s_number, new Precondition.Absent())), DataReason.Taken);
        Assert.Equal(Seq("b"), await store.Run(KeyValue.Scan("prices")).RunAsync(token));
        Assert.Equal((1, live), Assert.Single((await store.Run(KeyValue.Get("prices", "b", s_number)).RunAsync(token)).ToSeq()));
    }

    [Fact]
    public async Task EventVersionsCannotCreateOrRemoveValues() {
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(KeyValue.Set("prices", "part", 3, s_number, new Precondition.AtVersion(0))), DataReason.Unsupported);
        _ = Expect.FailedReason(store.Check(KeyValue.Remove("prices", "part", new Precondition.AtVersion(1))), DataReason.Unsupported);
    }
}
