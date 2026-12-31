using System.Diagnostics;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TransactionTests(Fixtures fixtures) {
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    private static readonly DocumentSet<int> s_orders = new("orders", s_number);
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(1));

    // --- [EXECUTION]

    [Fact]
    public async Task ContentionRetriesTheEntireTransactionWithoutReplayingItsInnerWriteInPlace() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(s_now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(1)))).RunAsync(token);
        Atom<int> attempts = Atom(0);
        StreamKey stream = new(Guid.NewGuid());
        Operation<StreamReceipt> append = Events.Append<Movement>(stream, [new(5)], new Precondition.Absent());
        Atom<int> writes = Atom(0);
        Operation<int> contested = Operation.For<StoreInterpreter, int>(Replay.Atomic, (_, _) => Execution.Direct(writes.SwapIO(static count => count + 1)
            .Bind(count => count is 1 ? IO.fail<int>(Fault.Of(StorageReason.Contended, stream)) : IO.pure(count))));
        Operation<StreamReceipt> transaction = Operation.Transaction(tx =>
            from attempt in attempts.SwapIO(static previous => previous + 1)
            from receipt in tx.Run(append)
            from accepted in tx.Run(contested)
            select receipt, replayOnRollback: true);

        StreamReceipt committed = await store.Run(transaction).RunAsync(token);
        Assert.Equal((2, 2), (attempts.Value, writes.Value));
        Assert.Equal(1, committed.Version);
        Assert.Equal(5, Assert.Single(await store.Run(Events.Read<Movement>(stream)).RunAsync(token)).Data.Delta);
    }

    [Fact]
    public async Task AnInteractiveReadKeepsItsParentTraceThroughApplicativeComposition() {
        using ActivitySource source = new(nameof(TransactionTests));
        using ActivityListener listener = new() {
            ShouldListenTo = candidate => ReferenceEquals(candidate, source),
            Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
        };
        ActivitySource.AddActivityListener(listener);
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(s_now, new ExecutionPolicy(Trace: source)).RunAsync(token);
        Operation<ActivitySpanId> child = KeyValue.Scan("keys").Map(static _ => Activity.Current?.ParentSpanId ?? default);
        Operation<(ActivitySpanId Parent, ActivitySpanId Seen)> read = Operation.Transaction(tx =>
            from parent in IO.lift(static () => Activity.Current?.SpanId ?? default)
            from inner in tx.Run(child)
            select (parent, inner));

        (ActivitySpanId parent, ActivitySpanId seen) = await store.Run(Operation.Apply(read.Map<Func<int, (ActivitySpanId, ActivitySpanId)>>(
            static result => _ => result), Operation.Pure(1)).As()).RunAsync(token);
        Assert.NotEqual(default, parent);
        Assert.Equal(parent, seen);
    }

    [Fact]
    public async Task CancellationAfterTheFirstWriteRollsBackAndReleasesTheWriter() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        SqliteAddress address = new(FilePath.From(await fixtures.PathAsync("orders.db")).ThrowIfFail());
        await using (Store store = await address.Open(s_now).RunAsync(token)) {
            Operation<Unit> transaction = Operation.Transaction(tx =>
                tx.Run(s_orders.Put("draft", 1)).Bind(_ => IO.liftVAsync(async env => {
                    await stop.CancelAsync().ConfigureAwait(false);
                    env.Token.ThrowIfCancellationRequested();
                    return unit;
                })));
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => store.Run(transaction).RunAsync(stop.Token).AsTask());
            _ = await store.Run(s_orders.Put("next", 2, new Precondition.Absent())).RunAsync(token);
        }

        await using Store reopened = await address.Open(s_now).RunAsync(token);
        Assert.Equal("next", Assert.Single(await reopened.Run(Document.List("orders")).RunAsync(token)).Key);
    }

    // --- [CLOCKS]

    [Fact]
    public async Task ATransactionPinsItsClockWhileAnotherReaderSeesOnlyTheLastCommit() {
        CancellationToken token = TestContext.Current.CancellationToken;
        SqliteAddress address = new(FilePath.From(await fixtures.PathAsync("orders.db")).ThrowIfFail());
        FakeTimeProvider clock = new();
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store writer = await address.Open(now).RunAsync(token);
        await using Store reader = await address.Open(now).RunAsync(token);
        Operation<Seq<string>> keys = KeyValue.Scan("orders");
        _ = await writer.Run(KeyValue.Set("orders", "old", 1, s_number, expiry: NodaTime.Duration.FromMinutes(1))).RunAsync(token);

        (Seq<string> inside, Seq<string> outside) = await writer.Run(Operation.Transaction(tx =>
            from added in tx.Run(KeyValue.Set("orders", "new", 2, s_number))
            from advanced in IO.lift(() => clock.Advance(TimeSpan.FromMinutes(1)))
            from held in tx.Run(keys)
            from committed in reader.Run(keys)
            select (held, committed))).RunAsync(token);

        Assert.Equal(Seq("new", "old"), inside);
        Assert.Empty(outside);
        Assert.Equal(Seq("new"), await reader.Run(keys).RunAsync(token));
    }

    [Fact]
    public async Task AnExpiredCellCannotProtectItsOldRevisionOrShortenTheNextPage() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FakeTimeProvider clock = new();
        SqliteAddress address = new(FilePath.From(await fixtures.PathAsync("prices.db")).ThrowIfFail());
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        Revision stale;
        await using (Store writer = await address.Open(now).RunAsync(token)) {
            stale = await writer.Run(KeyValue.Set("prices", "a", 1, s_number, expiry: NodaTime.Duration.FromMinutes(1))).RunAsync(token);
            _ = await writer.Run(KeyValue.Set("prices", "b", 2, s_number)).RunAsync(token);
            clock.Advance(TimeSpan.FromMinutes(1) - TimeSpan.FromTicks(1));
            _ = await Expect.FailReasonAsync(writer.Run(KeyValue.Set("prices", "a", 3, s_number, new Precondition.Absent())), StorageReason.Taken);
        }

        clock.Advance(TimeSpan.FromTicks(1));
        await using Store reader = await address.Open(now).RunAsync(token);
        Assert.Equal(Seq("b"), await reader.Run(KeyValue.Scan("prices", new Page(Limit: 1))).RunAsync(token));
        _ = await Expect.FailReasonAsync(reader.Run(KeyValue.Remove("prices", "a", new Precondition.Exists())), StorageReason.NotFound);
        _ = await reader.Run(KeyValue.Set("prices", "a", 3, s_number, new Precondition.Absent())).RunAsync(token);
        _ = await Expect.FailReasonAsync(reader.Run(KeyValue.Remove("prices", "a", new Precondition.Matching(stale))), StorageReason.Conflict);
        clock.AdjustTime(clock.GetUtcNow().AddMinutes(-1));
        Assert.Equal(3, Assert.Single((await reader.Run(KeyValue.Get("prices", "a", s_number)).RunAsync(token)).ToSeq()).Value);
    }

    [Fact]
    public async Task AClockStepBackAndAReopenCannotReviveADeletedVersionsWriteRights() {
        CancellationToken token = TestContext.Current.CancellationToken;
        SqliteAddress address = new(FilePath.From(await fixtures.PathAsync("orders.db")).ThrowIfFail());
        FakeTimeProvider clock = new();
        DateTimeOffset start = clock.GetUtcNow();
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        Revision first;
        await using (Store store = await address.Open(now).RunAsync(token)) {
            first = await store.Run(s_orders.Put("invoice", 7)).RunAsync(token);
            clock.Advance(TimeSpan.FromDays(1));
            _ = await store.Run(s_orders.Put("invoice", 8)).RunAsync(token);
            Assert.True(await store.Run(Document.Delete("orders", "invoice")).RunAsync(token));
        }

        clock.AdjustTime(start);
        await using Store reopened = await address.Open(now).RunAsync(token);
        Revision next = await reopened.Run(s_orders.Put("invoice", 7)).RunAsync(token);
        _ = await Expect.FailReasonAsync(reopened.Run(Document.Delete("orders", "invoice", new Precondition.Matching(first))), StorageReason.Conflict);
        Assert.Equal(next, Assert.Single(await reopened.Run(Document.List("orders")).RunAsync(token)).Revision);
    }

    // --- [REFUSALS]

    [Fact]
    public async Task AnInMemoryDatabaseCannotOfferAWalCheckpoint() {
        await using Store store = await new SqliteAddress().Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(SqliteAddress.Checkpoint(SqliteCheckpoint.Truncate)), StorageReason.Unsupported);
    }

    [Fact]
    public async Task AStoreWithoutSubscribersRefusesTheirRetentionPolicy() {
        await using Store store = await new SqliteAddress().Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(new Maintenance(SilentSubscribers: NodaTime.Duration.FromMinutes(1)).Run()), StorageReason.Unsupported);
    }

    [Fact]
    public async Task ABackupInsideAWriteTransactionCannotPublishAnUncommittedSnapshot() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("copy.db")).ThrowIfFail();
        await using Store store = await new SqliteAddress().Open(s_now).RunAsync(token);
        Operation<Unit> backup = Operation.Transaction(tx =>
            tx.Run(s_orders.Put("pending", 1)).Bind(_ => tx.Run(SqliteAddress.Backup(path, TimeProvider.System))));
        _ = await Expect.FailReasonAsync(store.Run(backup), StorageReason.Unsupported);
        Assert.Empty(Directory.EnumerateFileSystemEntries(path.Folder.To()));
        Assert.Empty(await store.Run(Document.List("orders")).RunAsync(token));
    }

    [Fact]
    public async Task AReadTransactionCannotPersistADocumentWrite() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(s_now).RunAsync(token);
        Operation<Revision> write = s_orders.Put("invoice", 7);
        _ = await Expect.FailReasonAsync(store.Run(write.In(new Scope.ReadTransaction())), StorageReason.Unsupported);
        Assert.Empty(await store.Run(Document.List("orders")).RunAsync(token));
    }

    [Fact]
    public async Task NestedTransactionsCannotCommitIndependently() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(s_now).RunAsync(token);
        Operation<Revision> write = s_orders.Put("invoice", 7);
        _ = Expect.FailedReason(store.Check(write.In(new Scope.WriteTransaction()).In(new Scope.WriteTransaction())), StorageReason.Invalid);
        _ = await Expect.FailReasonAsync(store.Run(Operation.Transaction(tx => tx.Run(Operation.Transaction(inner => inner.Run(write))))), StorageReason.Invalid);
        Assert.Empty(await store.Run(Document.List("orders")).RunAsync(token));
    }

    // --- [EVENTS]

    [Fact(Timeout = 15000)]
    public async Task AnExternalWriterRefusesTheWholeAppendAndReleasesTheSameStreamVersionForRetry() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("contended.db")).ThrowIfFail();
        SqliteAddress address = new(path, BusyTimeout: NodaTime.Duration.FromMilliseconds(20));
        StreamKey stream = new(Guid.NewGuid());
        await using Store writer = await address.Open(s_now).RunAsync(token);
        _ = await writer.Run(Events.Append<Movement>(stream, [new(1)])).RunAsync(token);
        await using (SqliteConnection external = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Pooling = false }.ConnectionString)) {
            await external.OpenAsync(token);
            await using SqliteTransaction claim = external.BeginTransaction(deferred: false);
            _ = await Expect.FailReasonAsync(writer.Run(Events.Append<Movement>(stream, [new(2), new(3)], new Precondition.AtVersion(1))), StorageReason.Contended);
        }

        _ = await writer.Run(Events.Append<Movement>(stream, [new(-1)], new Precondition.AtVersion(1))).RunAsync(token);
        await using Store reader = await address.Open(s_now).RunAsync(token);
        Seq<RecordedEvent<Movement>> history = await reader.Run(Events.Read<Movement>(stream)).RunAsync(token);
        Assert.Equal(Seq((1L, 1), (2L, -1)), history.Map(static row => (row.Version, row.Data.Delta)));
    }

    [Fact]
    public async Task AFailureOnTheSecondTagCannotLeaveAnEventOrSpendItsVersion() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("tags.db")).ThrowIfFail();
        SqliteAddress address = new(path);
        StreamKey stream = new(Guid.NewGuid());
        Seq<(string Kind, string Value)> tags = [("book", "west"), ("currency", "USD")];
        await using (Store writer = await address.Open(s_now).RunAsync(token)) {
            _ = await writer.Run(Events.Append<Movement>(stream, [new(1)])).RunAsync(token);
            await using SqliteConnection external = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Pooling = false }.ConnectionString);
            await external.OpenAsync(token);
            await using SqliteCommand interrupt = external.CreateCommand();
            interrupt.CommandText = """
                CREATE TRIGGER reject_second BEFORE INSERT ON _event_tags
                WHEN EXISTS (SELECT 1 FROM _event_tags)
                BEGIN SELECT RAISE(ABORT, 'interrupted'); END
                """;
            _ = await interrupt.ExecuteNonQueryAsync(token);
            _ = await Expect.FailReasonAsync(writer.Run(Events.Append<Movement>(stream, [new(2)], new Precondition.AtVersion(1), tags)), StorageReason.Invalid);
            await using SqliteCommand remaining = external.CreateCommand();
            remaining.CommandText = "SELECT count(*) FROM _event_tags";
            Assert.Equal(0L, Assert.IsType<long>(await remaining.ExecuteScalarAsync(token)));
            await using SqliteCommand release = external.CreateCommand();
            release.CommandText = "DROP TRIGGER reject_second";
            _ = await release.ExecuteNonQueryAsync(token);
        }

        await using Store reopened = await address.Open(s_now).RunAsync(token);
        _ = await reopened.Run(Events.Append<Movement>(stream, [new(-2)], new Precondition.AtVersion(1), tags)).RunAsync(token);
        Seq<RecordedEvent<Movement>> history = await reopened.Run(Events.Read<Movement>(stream)).RunAsync(token);
        Assert.Equal(Seq((1L, 1), (2L, -2)), history.Map(static row => (row.Version, row.Data.Delta)));
        Assert.Equal(tags.Order(), history[^1].Tags.Order());
    }

    [Fact]
    public async Task AParameterChunkBoundaryCannotCollapseIdentityRowsOrMisattachTheirTags() {
        CancellationToken token = TestContext.Current.CancellationToken;
        SqliteAddress address = new(FilePath.From(await fixtures.PathAsync("events.db")).ThrowIfFail());
        StreamKey stream = new(Guid.NewGuid());
        Seq<Movement> batch = toSeq(Enumerable.Range(1, 8193).Select(static n => new Movement(n)));
        StreamReceipt receipt;
        await using (Store store = await address.Open(s_now).RunAsync(token)) {
            _ = await store.Run(Events.Append<Movement>(new StreamKey(Guid.NewGuid()), [new(-1)])).RunAsync(token);
            receipt = await store.Run(Events.Append(stream, batch, tags: [("batch", "all")])).RunAsync(token);
        }

        await using Store reader = await address.Open(s_now).RunAsync(token);
        Seq<RecordedEvent<Movement>> log = await reader.Run(Events.Read<Movement>(tags: [("batch", "all")])).RunAsync(token);
        Assert.Equal(Enumerable.Range(1, batch.Count).Select(n => (stream, (long)n, n)), log.Map(static row => (row.Stream, row.Version, row.Data.Delta)));
        Assert.True(log.AsEnumerable().Zip(log.AsEnumerable().Skip(1)).All(static pair => pair.First.Sequence < pair.Second.Sequence));
        Assert.Equal(new StreamReceipt(stream, batch.Count, log[^1].Sequence), receipt);
    }
}
