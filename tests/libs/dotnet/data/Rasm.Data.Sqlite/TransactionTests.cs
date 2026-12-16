using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Sqlite.Tests;

public sealed class TransactionTests(Fixtures fixtures) {
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(1));

    [Fact]
    public async Task ATransactionPinsItsClockWhileAnotherReaderSeesOnlyTheLastCommit() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        SqliteAddress address = new(FilePath.From(Path.Join(folder.FullName, "orders.db")).ThrowIfFail());
        FakeTimeProvider clock = new();
        IO<Instant> now = IO.lift(() => clock.GetUtcNow().ToInstant());
        await using Store writer = await address.Open(now).RunAsync(token);
        await using Store reader = await address.Open(now).RunAsync(token);
        Op<Seq<string>> keys = KeyValue.Scan("orders");
        _ = await writer.Run(KeyValue.Set("orders", "old", 1, s_number, expiry: NodaTime.Duration.FromMinutes(1))).RunAsync(token);

        (Seq<string> inside, Seq<string> outside) = await writer.Run(Op.Transaction(tx =>
            from added in tx.Run(KeyValue.Set("orders", "new", 2, s_number))
            from advanced in IO.lift(() => clock.Advance(TimeSpan.FromMinutes(1)))
            from held in tx.Run(keys)
            from committed in reader.Run(keys)
            select (held, committed))).RunAsync(token);

        Assert.Equal(Seq("new", "old"), inside);
        Assert.Empty(outside);
        Assert.Equal(Seq("new"), await reader.Run(keys).RunAsync(token));
        _ = await Expect.FailReasonAsync(writer.Run(KeyValue.Remove("orders", "old", new Precondition.Exists())), DataReason.NotFound);
        _ = await writer.Run(KeyValue.Set("orders", "old", 3, s_number, new Precondition.Absent())).RunAsync(token);
        Assert.Equal(Seq("new", "old"), await reader.Run(keys).RunAsync(token));
    }

    [Fact]
    public async Task CancellationAfterTheFirstWriteRollsBackAndReleasesTheWriter() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        SqliteAddress address = new(FilePath.From(Path.Join(folder.FullName, "orders.db")).ThrowIfFail());
        await using (Store store = await address.Open(s_now).RunAsync(token)) {
            Op<Unit> transaction = Op.Transaction(tx =>
                from first in tx.Run(Document.Put("orders", "draft", 1, s_number))
                from cancelled in IO.liftVAsync(async env => {
                    await stop.CancelAsync().ConfigureAwait(false);
                    env.Token.ThrowIfCancellationRequested();
                    return unit;
                })
                select cancelled);
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => store.Run(transaction).RunAsync(stop.Token).AsTask());
            _ = await store.Run(Document.Put("orders", "next", 2, s_number, new Precondition.Absent())).RunAsync(token);
        }
        await using Store reopened = await address.Open(s_now).RunAsync(token);
        Assert.Equal("next", Assert.Single(await reopened.Run(Document.List("orders")).RunAsync(token)).Key);
    }

    [Fact]
    public async Task AClockStepBackAndAReopenCannotReviveADeletedVersionsWriteRights() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        SqliteAddress address = new(FilePath.From(Path.Join(folder.FullName, "orders.db")).ThrowIfFail());
        Revision first;
        await using (Store store = await address.Open(s_now).RunAsync(token)) {
            first = await store.Run(Document.Put("orders", "invoice", 7, s_number)).RunAsync(token);
            _ = await store.Run(Document.Delete("orders", "invoice")).RunAsync(token);
        }

        await using Store reopened = await address.Open(IO.pure(Instant.FromUnixTimeMilliseconds(1))).RunAsync(token);
        Revision next = await reopened.Run(Document.Put("orders", "invoice", 7, s_number)).RunAsync(token);
        _ = await Expect.FailReasonAsync(reopened.Run(Document.Delete("orders", "invoice", new Precondition.Matching(first))), DataReason.Conflict);
        Assert.Equal(7, Guid.ParseExact(next.To(), "D").Version);
        Assert.Equal(next, Assert.Single(await reopened.Run(Document.List("orders")).RunAsync(token)).Revision);
    }

    [Fact]
    public async Task ReadScopesCannotHideWritesAndNestedTransactionsCannotCommitIndependently() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(s_now).RunAsync(token);
        Op<Revision> write = Document.Put("orders", "invoice", 7, s_number);
        _ = Expect.FailedReason(store.Check(write.In(new Scope.ReadTransaction())), DataReason.Unsupported);
        _ = Expect.FailedReason(store.Check(write.In(new Scope.Batch())), DataReason.Unsupported);
        _ = Expect.FailedReason(store.Check(write.In(new Scope.WriteTransaction()).In(new Scope.WriteTransaction())), DataReason.Invalid);
        _ = await Expect.FailReasonAsync(store.Run(Op.Transaction(tx => tx.Run(Op.Transaction(inner => inner.Run(write))))), DataReason.Invalid);
        Assert.Empty(await store.Run(Document.List("orders")).RunAsync(token));
    }

    [Fact]
    public async Task TwoWritersAtOneStreamVersionCanCommitOnlyOneWholeAppend() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        SqliteAddress address = new(FilePath.From(Path.Join(folder.FullName, "events.db")).ThrowIfFail(), BusyTimeout: NodaTime.Duration.FromSeconds(5));
        StreamKey stream = new(Guid.NewGuid());
        TaskCompletionSource start = new(TaskCreationOptions.RunContinuationsAsynchronously);
        async Task<Fin<StreamReceipt>> AppendAsync(Store store, int sign) {
            await start.Task.WaitAsync(token);
            using EnvIO env = EnvIO.New(token: token);
            return await store.Run(Events.Append<Movement>(stream, [new(sign), new(2 * sign)], new Precondition.AtVersion(0))).RunSafeAsync(env);
        }
        await using (Store left = await address.Open(s_now).RunAsync(token))
        await using (Store right = await address.Open(s_now).RunAsync(token)) {
            Task<Fin<StreamReceipt>> debit = AppendAsync(left, -1);
            Task<Fin<StreamReceipt>> credit = AppendAsync(right, 1);
            start.SetResult();
            Fin<StreamReceipt>[] results = await Task.WhenAll(debit, credit);
            _ = Expect.FailedReason(Assert.Single(results, static result => result.IsFail), DataReason.Conflict);
            Assert.Equal(2, Assert.Single(results, static result => result.IsSucc).ThrowIfFail().Version);
        }

        await using Store reopened = await address.Open(s_now).RunAsync(token);
        Seq<RecordedEvent<Movement>> history = await reopened.Run(Events.Read<Movement>(stream)).RunAsync(token);
        Assert.Equal(Seq(1L, 2L), history.Map(static item => item.Version));
        Assert.Equal(1, Math.Abs(history[0].Data.Delta));
        Assert.Equal(2 * history[0].Data.Delta, history[1].Data.Delta);
    }

    [Fact]
    public async Task AParameterChunkBoundaryCannotCollapseIdentityRowsOrMisattachTheirTags() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(s_now).RunAsync(token);
        StreamKey stream = new(Guid.NewGuid());
        Seq<Movement> batch = toSeq(Enumerable.Range(1, 8193).Select(static n => new Movement(n)));
        StreamReceipt receipt = await store.Run(Events.Append(stream, batch, tags: [("batch", "all")])).RunAsync(token);
        Seq<RecordedEvent<Movement>> log = await store.Run(Events.Read<Movement>(stream, [("batch", "all")])).RunAsync(token);
        Assert.Equal(Enumerable.Range(1, batch.Count).Select(static n => ((long)n, n)), log.Map(static row => (row.Version, row.Data.Delta)));
        Assert.Equal((log[^1].Sequence, (long)batch.Count), (receipt.LastSequence, receipt.Version));
    }
}
