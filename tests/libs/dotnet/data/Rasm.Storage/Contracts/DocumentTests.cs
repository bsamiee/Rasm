using NodaTime;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Contracts;

// --- [TESTS] ---------------------------------------------------------------------------

public abstract class StoreTests(Func<IO<Instant>, ValueTask<StoreAddress>> provision) {
    protected static StoreCodec<int> Number { get; } = new StoreCodec<int>.MsgPack();
    internal static IO<Instant> FixedTime { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));

    protected virtual IO<Instant> Now => FixedTime;

    protected ValueTask<StoreAddress> AddressAsync() => provision(Now);

    protected async ValueTask<Store> OpenAsync(Option<ExecutionPolicy> policy = default)
        => await (await AddressAsync()).Open(Now, policy).RunTestAsync();
}

public abstract class ListingTests(
    Func<IO<Instant>, ValueTask<StoreAddress>> provision,
    Func<string, Operation<Unit>> insert,
    Func<string, Operation<bool>> remove,
    Func<Page, Operation<Seq<string>>> list) : StoreTests(provision) {
    [Fact]
    public async Task PagingSurvivesADeletedCursorAndWritesOnBothSidesOfIt() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Seq("p6", "p2", "p4", "o1", "p8", "q1").Traverse(insert).As()).RunTestAsync();
        Page page = new(Prefix: "p", Limit: 2);
        Seq<string> first = await store.Run(list(page)).RunTestAsync();
        Assert.Equal(Seq("p2", "p4"), first);
        Assert.True(await store.Run(remove(first[^1])).RunTestAsync());
        _ = await store.Run(Seq("p1", "p5").Traverse(insert).As()).RunTestAsync();

        Seq<string> second = await store.Run(list(page with { After = first[^1] })).RunTestAsync();
        Assert.Equal(Seq("p5", "p6"), second);
        Assert.Equal(Seq("p8"), await store.Run(list(page with { After = second[^1] })).RunTestAsync());
        Assert.Empty(await store.Run(list(page with { After = "p8" })).RunTestAsync());
    }

    [Fact]
    public async Task AZeroPageSizeCannotBecomeAnUnboundedRead() {
        await using Store store = await OpenAsync();
        _ = await Expect.FailReasonAsync(store.Run(list(new Page(Limit: 0))), StorageReason.Invalid);
    }
}

public abstract class DocumentTests(Func<IO<Instant>, ValueTask<StoreAddress>> provision) : ListingTests(
    provision,
    static key => s_drafts.Put(key, 1).Map(static _ => unit),
    static key => Document.Delete("drafts", key),
    static page => Document.List("drafts", page).Map(static rows => rows.Map(static row => row.Key))) {
    private static readonly DocumentSet<int> s_drafts = new("drafts", Number);

    [Fact]
    public async Task TwoEditorsOfOneRevisionCannotBothCommitOrMixTheirPayloads() {
        StoreAddress address = await AddressAsync();
        ExecutionPolicy policy = new(Retry: Some<Schedule>(Schedule.recurs(1)));
        await using Store first = await address.Open(Now, policy).RunTestAsync();
        await using Store second = await address.Open(Now, policy).RunTestAsync();
        Revision prior = await first.Run(s_drafts.Put("page", 0)).RunTestAsync();
        async Task<(int Value, Fin<Revision> Result)> EditAsync(Store writer, int value)
            => (value, await Expect.RunSafeAsync(writer.Run(s_drafts.Put("page", value, new Precondition.Matching(prior)))));
        (int Value, Fin<Revision> Result)[] results = await Fixtures.TogetherAsync(() => EditAsync(first, -1), () => EditAsync(second, 65536));
        (int winningValue, Fin<Revision> revision) = Assert.Single(results, static result => result.Result.IsSucc);
        _ = Expect.FailedReason(Assert.Single(results, static result => result.Result.IsFail).Result, StorageReason.Conflict);

        await using Store reader = await address.Open(Now).RunTestAsync();
        Stored<int> row = Assert.Single((await reader.Run(s_drafts.Read("page")).RunTestAsync()).Bind(static entry => entry.Present).ToSeq());
        Assert.Equal((revision.ThrowIfFail(), winningValue), (row.Revision, row.Value));
    }

    [Fact]
    public async Task RecreatingADeletedDocumentCannotAuthorizeAnOldEditorEvenWithAFrozenClock() {
        await using Store store = await OpenAsync();
        Revision old = await store.Run(s_drafts.Put("page", 2)).RunTestAsync();
        Precondition matching = new Precondition.Matching(old);
        Assert.True(await store.Run(Document.Delete("drafts", "page", matching)).RunTestAsync());
        Revision replacement = await store.Run(s_drafts.Put("page", 3, new Precondition.Absent())).RunTestAsync();

        _ = await Expect.FailReasonAsync(store.Run(s_drafts.Put("page", 4, matching)), StorageReason.Conflict);
        _ = await Expect.FailReasonAsync(store.Run(Document.Delete("drafts", "page", matching)), StorageReason.Conflict);
        Stored<int> current = Assert.Single((await store.Run(s_drafts.Read("page")).RunTestAsync()).Bind(static entry => entry.Present).ToSeq());
        Assert.Equal((replacement, 3), (current.Revision, current.Value));
    }

    [Fact]
    public async Task ANewerSchemaSurvivesAnOlderReaderWithoutAttemptingToDecodeItsPayload() {
        await using Store store = await OpenAsync();
        EncodedBytes future = new(CodecKind.MsgPack, new byte[] { 0x92, 0xc0, 0xc3 });
        _ = await store.Run(Document.Put("drafts", "page", future, schemaVersion: 2)).RunTestAsync();

        Stored<EncodedBytes> held = Assert.IsType<DocumentEntry<int>.Incompatible>(Assert.Single(
            (await store.Run((s_drafts with { Schema = new SchemaRange(Maximum: 1) }).Read("page")).RunTestAsync()).ToSeq())).Raw;
        EncodedBytes original = held.Value;
        Assert.Equal(future.Bytes.ToArray(), original.Bytes.ToArray());
        Assert.Equal(future.Bytes.Length, held.ByteCount);
        Error broken = Assert.IsType<DocumentEntry<int>.Corrupt>(Assert.Single(
            (await store.Run((s_drafts with { Schema = new SchemaRange(Maximum: 2) }).Read("page")).RunTestAsync()).ToSeq())).Error;
        Assert.True(StorageReason.Unreadable.IsCauseOf(broken));
    }

    [Fact]
    public async Task AFailedCreateCannotReplaceTheCurrentSchemaOrGrantNewWriteRights() {
        await using Store store = await OpenAsync();
        Revision revision = await store.Run((s_drafts with { WriteVersion = 1 }).Put("page", 7)).RunTestAsync();
        _ = await Expect.FailReasonAsync(store.Run((s_drafts with { WriteVersion = 2 }).Put("page", 9, new Precondition.Absent())), StorageReason.Taken);
        Stored<int> row = Assert.Single((await store.Run(s_drafts.Read("page")).RunTestAsync()).Bind(static entry => entry.Present).ToSeq());
        Assert.Equal((revision, Some(1), 7), (row.Revision, row.SchemaVersion, row.Value));
    }

    [Fact]
    public async Task AnEventVersionIsRejectedBeforePlanningAnyDocumentMutation() {
        await using Store store = await OpenAsync();
        Precondition version = new Precondition.AtVersion(0);
        _ = Expect.FailedReason(store.Check(s_drafts.Put("a", 1, version)), StorageReason.Unsupported);
        _ = Expect.FailedReason(store.Check(Document.Put("drafts", "a", new EncodedBytes(CodecKind.MsgPack, new byte[] { 1 }), version)), StorageReason.Unsupported);
        _ = Expect.FailedReason(store.Check(Document.Delete("drafts", "a", version)), StorageReason.Unsupported);
    }
}

public abstract class ValueTests(Func<IO<Instant>, ValueTask<StoreAddress>> provision) : ListingTests(
    provision,
    static key => KeyValue.Set("prices", key, 1, Number).Map(static _ => unit),
    static key => KeyValue.Remove("prices", key),
    static page => KeyValue.Scan("prices", page)) {
    [Fact]
    public async Task TheLargestUnicodeScalarAfterAPrefixIsStillInsideThePage() {
        await using Store store = await OpenAsync();
        const string Last = "p\U0010FFFFx";
        _ = await store.Run(Seq("p", Last, "q").Traverse(static key => KeyValue.Set("prices", key, 1, Number)).As()).RunTestAsync();
        Assert.Equal(Last, Assert.Single(await store.Run(KeyValue.Scan("prices", new Page("p", "p"))).RunTestAsync()));
    }

    [Fact]
    public async Task ARepeatedClockTickCannotReviveAStaleCompareAndSwapEvenForIdenticalBytes() {
        await using Store store = await OpenAsync();
        Revision before = await store.Run(KeyValue.Set("prices", "part", 2, Number)).RunTestAsync();
        Precondition stale = new Precondition.Matching(before);
        Revision after = await store.Run(KeyValue.Set("prices", "part", 2, Number, stale)).RunTestAsync();

        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Remove("prices", "part", stale)), StorageReason.Conflict);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "part", 3, Number, stale)), StorageReason.Conflict);
        Assert.Equal((2, after), Assert.Single((await store.Run(KeyValue.Get("prices", "part", Number)).RunTestAsync()).ToSeq()));
    }

    [Fact]
    public async Task MissingAndOccupiedKeysRefuseOppositeConditionsWithoutChangingTheIndex() {
        await using Store store = await OpenAsync();
        Revision live = await store.Run(KeyValue.Set("prices", "b", 1, Number)).RunTestAsync();
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "a", 2, Number, new Precondition.Exists())), StorageReason.NotFound);
        _ = await Expect.FailReasonAsync(store.Run(KeyValue.Set("prices", "b", 3, Number, new Precondition.Absent())), StorageReason.Taken);
        Assert.Equal(Seq("b"), await store.Run(KeyValue.Scan("prices")).RunTestAsync());
        Assert.Equal((1, live), Assert.Single((await store.Run(KeyValue.Get("prices", "b", Number)).RunTestAsync()).ToSeq()));
    }

    [Fact]
    public async Task EventVersionsCannotCreateOrRemoveValues() {
        await using Store store = await OpenAsync();
        _ = Expect.FailedReason(store.Check(KeyValue.Set("prices", "part", 3, Number, new Precondition.AtVersion(0))), StorageReason.Unsupported);
        _ = Expect.FailedReason(store.Check(KeyValue.Remove("prices", "part", new Precondition.AtVersion(1))), StorageReason.Unsupported);
    }
}
