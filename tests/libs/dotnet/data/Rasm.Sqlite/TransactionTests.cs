using System.Diagnostics;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TransactionTests(Fixtures fixtures) : StoreTests(static _ => ValueTask.FromResult<StoreAddress>(new SqliteAddress().WithEvent<Movement>("movement"))) {
    private sealed record Adjustment(int Delta);
    private static readonly DocumentSet<int> s_orders = new("orders", Number);

    // --- [EXECUTION]

    [Fact]
    public async Task ReopeningReadOnlyCanDecodeEachEventByItsRecordedNameAfterATypeChange() {
        FilePath path = await fixtures.DatabaseAsync("history.db");
        SqliteAddress address = new(path);
        StreamKey stream = new(Guid.NewGuid());
        await using (Store writer = await address.WithEvent<Movement>("debit").WithEvent<Adjustment>("credit").Open(Now).RunTestAsync())
            _ = await writer.Run(Events.Append<object>(stream, [new Movement(-2), new Adjustment(3)])).RunTestAsync();

        SqliteAddress renamed = (address with { ReadOnly = true }).WithEvent<Adjustment>("debit").WithEvent<Movement>("credit");
        await using Store reader = await renamed.Open(Now).RunTestAsync();
        Seq<RecordedEvent<object>> history = await reader.Run(Events.Read<object>(stream)).RunTestAsync();
        Assert.Equal(new Adjustment(-2), Assert.IsType<Adjustment>(history[0].Data));
        Assert.Equal(new Movement(3), Assert.IsType<Movement>(history[1].Data));
        Assert.Equal(2L, Assert.Single(await reader.Run(Events.Read<Movement>(stream)).RunTestAsync()).Version);
        _ = await Expect.FailReasonAsync(reader.Run(Events.Append<Movement>(stream, [new(5)])), StorageReason.AccessDenied);
    }

    [Fact]
    public async Task ContentionRetriesTheEntireTransactionWithoutReplayingItsInnerWriteInPlace() {
        await using Store store = await OpenAsync(new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(1))));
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

        StreamReceipt committed = await store.Run(transaction).RunTestAsync();
        Assert.Equal((2, 2), (attempts.Value, writes.Value));
        Assert.Equal(1, committed.Version);
        Assert.Equal(5, Assert.Single(await store.Run(Events.Read<Movement>(stream)).RunTestAsync()).Data.Delta);
    }

    [Fact]
    public async Task AnInteractiveReadKeepsItsParentTraceThroughApplicativeComposition() {
        using ActivitySource source = new(nameof(TransactionTests));
        using ActivityListener listener = new() {
            ShouldListenTo = candidate => ReferenceEquals(candidate, source),
            Sample = static (ref _) => ActivitySamplingResult.AllDataAndRecorded,
        };
        ActivitySource.AddActivityListener(listener);
        await using Store store = await OpenAsync(new ExecutionPolicy(Trace: source));
        Operation<ActivitySpanId> child = KeyValue.Scan("keys").Map(static _ => Activity.Current?.ParentSpanId ?? default);
        Operation<(ActivitySpanId Parent, ActivitySpanId Seen)> read = Operation.Transaction(tx =>
            from parent in IO.lift(static () => Activity.Current?.SpanId ?? default)
            from inner in tx.Run(child)
            select (parent, inner));

        (ActivitySpanId parent, ActivitySpanId seen) = await store.Run(Operation.Apply(read.Map<Func<int, (ActivitySpanId, ActivitySpanId)>>(
            static result => _ => result), Operation.Pure(1)).As()).RunTestAsync();
        Assert.NotEqual(default, parent);
        Assert.Equal(parent, seen);
    }

    [Fact]
    public async Task CancellationAfterTheFirstWriteRollsBackAndReleasesTheWriter() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        SqliteAddress address = new(await fixtures.DatabaseAsync("orders.db"));
        await using (Store store = await address.Open(Now).RunAsync(token)) {
            Operation<Unit> transaction = Operation.Transaction(tx =>
                tx.Run(s_orders.Put("draft", 1)).Bind(_ => IO.liftVAsync(async env => {
                    await stop.CancelAsync().ConfigureAwait(false);
                    env.Token.ThrowIfCancellationRequested();
                    return unit;
                })));
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => store.Run(transaction).RunAsync(stop.Token).AsTask());
            _ = await store.Run(s_orders.Put("next", 2, new Precondition.Absent())).RunAsync(token);
        }

        await using Store reopened = await address.Open(Now).RunAsync(token);
        Assert.Equal("next", Assert.Single(await reopened.Run(Document.List("orders")).RunAsync(token)).Key);
    }

    // --- [CLOCKS]

    [Fact]
    public async Task ATransactionPinsItsClockWhileAnotherReaderSeesOnlyTheLastCommit() {
        SqliteAddress address = new(await fixtures.DatabaseAsync("orders.db"));
        FakeTimeProvider clock = new();
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store writer = await address.Open(now).RunTestAsync();
        await using Store reader = await address.Open(now).RunTestAsync();
        Operation<Seq<string>> keys = KeyValue.Scan("orders");
        _ = await writer.Run(KeyValue.Set("orders", "old", 1, Number, expiry: NodaTime.Duration.FromMinutes(1))).RunTestAsync();

        (Seq<string> inside, Seq<string> outside) = await writer.Run(Operation.Transaction(tx =>
            from added in tx.Run(KeyValue.Set("orders", "new", 2, Number))
            from advanced in IO.lift(() => clock.Advance(TimeSpan.FromMinutes(1)))
            from held in tx.Run(keys)
            from committed in reader.Run(keys)
            select (held, committed))).RunTestAsync();

        Assert.Equal(Seq("new", "old"), inside);
        Assert.Empty(outside);
        Assert.Equal(Seq("new"), await reader.Run(keys).RunTestAsync());
    }

    [Fact]
    public async Task AnExpiredCellCannotProtectItsOldRevisionOrShortenTheNextPage() {
        FakeTimeProvider clock = new();
        SqliteAddress address = new(await fixtures.DatabaseAsync("prices.db"));
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        Revision stale;
        await using (Store writer = await address.Open(now).RunTestAsync()) {
            stale = await writer.Run(KeyValue.Set("prices", "a", 1, Number, expiry: NodaTime.Duration.FromMinutes(1))).RunTestAsync();
            _ = await writer.Run(KeyValue.Set("prices", "b", 2, Number)).RunTestAsync();
            clock.Advance(TimeSpan.FromMinutes(1) - TimeSpan.FromTicks(1));
            _ = await Expect.FailReasonAsync(writer.Run(KeyValue.Set("prices", "a", 3, Number, new Precondition.Absent())), StorageReason.Taken);
        }

        clock.Advance(TimeSpan.FromTicks(1));
        await using Store reader = await address.Open(now).RunTestAsync();
        Assert.Equal(Seq("b"), await reader.Run(KeyValue.Scan("prices", new Page(Limit: 1))).RunTestAsync());
        _ = await Expect.FailReasonAsync(reader.Run(KeyValue.Remove("prices", "a", new Precondition.Exists())), StorageReason.NotFound);
        _ = await reader.Run(KeyValue.Set("prices", "a", 3, Number, new Precondition.Absent())).RunTestAsync();
        _ = await Expect.FailReasonAsync(reader.Run(KeyValue.Remove("prices", "a", new Precondition.Matching(stale))), StorageReason.Conflict);
        clock.AdjustTime(clock.GetUtcNow().AddMinutes(-1));
        Assert.Equal(3, Assert.Single((await reader.Run(KeyValue.Get("prices", "a", Number)).RunTestAsync()).ToSeq()).Value);
    }

    [Fact]
    public async Task AClockStepBackAndAReopenCannotReviveADeletedVersionsWriteRights() {
        SqliteAddress address = new(await fixtures.DatabaseAsync("orders.db"));
        FakeTimeProvider clock = new();
        DateTimeOffset start = clock.GetUtcNow();
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        Revision first;
        await using (Store store = await address.Open(now).RunTestAsync()) {
            first = await store.Run(s_orders.Put("invoice", 7)).RunTestAsync();
            clock.Advance(TimeSpan.FromDays(1));
            _ = await store.Run(s_orders.Put("invoice", 8)).RunTestAsync();
            Assert.True(await store.Run(Document.Delete("orders", "invoice")).RunTestAsync());
        }

        clock.AdjustTime(start);
        await using Store reopened = await address.Open(now).RunTestAsync();
        Revision next = await reopened.Run(s_orders.Put("invoice", 7)).RunTestAsync();
        _ = await Expect.FailReasonAsync(reopened.Run(Document.Delete("orders", "invoice", new Precondition.Matching(first))), StorageReason.Conflict);
        Assert.Equal(next, Assert.Single(await reopened.Run(Document.List("orders")).RunTestAsync()).Revision);
    }

    // --- [REFUSALS]

    [Fact]
    public async Task AnInMemoryDatabaseCannotOfferAWalCheckpoint() {
        await using Store store = await OpenAsync();
        _ = Expect.FailedReason(store.Check(SqliteAddress.Checkpoint(SqliteCheckpoint.Truncate)), StorageReason.Unsupported);
    }

    [Fact]
    public async Task AStoreWithoutSubscribersRefusesTheirRetentionPolicy() {
        await using Store store = await OpenAsync();
        _ = Expect.FailedReason(store.Check(new Maintenance(SilentSubscribers: NodaTime.Duration.FromMinutes(1)).Run()), StorageReason.Unsupported);
    }

    [Fact]
    public async Task ABackupInsideAWriteTransactionCannotPublishAnUncommittedSnapshot() {
        FilePath path = await fixtures.DatabaseAsync("copy.db");
        await using Store store = await OpenAsync();
        Operation<Unit> backup = Operation.Transaction(tx =>
            tx.Run(s_orders.Put("pending", 1)).Bind(_ => tx.Run(SqliteAddress.Backup(path, TimeProvider.System))));
        _ = await Expect.FailReasonAsync(store.Run(backup), StorageReason.Unsupported);
        Assert.Empty(Directory.EnumerateFileSystemEntries(path.Folder.To()));
        Assert.Empty(await store.Run(Document.List("orders")).RunTestAsync());
    }

    [Fact]
    public async Task AReadTransactionCannotPersistADocumentWrite() {
        await using Store store = await OpenAsync();
        Operation<Revision> write = s_orders.Put("invoice", 7);
        _ = await Expect.FailReasonAsync(store.Run(write.In(new Scope.ReadTransaction())), StorageReason.Unsupported);
        Assert.Empty(await store.Run(Document.List("orders")).RunTestAsync());
    }

    [Fact]
    public async Task NestedTransactionsCannotCommitIndependently() {
        await using Store store = await OpenAsync();
        Operation<Revision> write = s_orders.Put("invoice", 7);
        _ = Expect.FailedReason(store.Check(write.In(new Scope.WriteTransaction()).In(new Scope.WriteTransaction())), StorageReason.Invalid);
        _ = await Expect.FailReasonAsync(store.Run(Operation.Transaction(tx => tx.Run(Operation.Transaction(inner => inner.Run(write))))), StorageReason.Invalid);
        Assert.Empty(await store.Run(Document.List("orders")).RunTestAsync());
    }

    // --- [EVENTS]

    [Fact(Timeout = 15000)]
    public async Task AnExternalWriterRefusesTheWholeAppendAndReleasesTheSameStreamVersionForRetry() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = await fixtures.DatabaseAsync("contended.db");
        SqliteAddress address = new SqliteAddress(path, BusyTimeout: NodaTime.Duration.FromMilliseconds(20)).WithEvent<Movement>("movement");
        StreamKey stream = new(Guid.NewGuid());
        await using Store writer = await address.Open(Now).RunAsync(token);
        _ = await writer.Run(Events.Append<Movement>(stream, [new(1)])).RunAsync(token);
        await using (SqliteConnection external = path.Connection()) {
            await external.OpenAsync(token);
            await using SqliteTransaction claim = external.BeginTransaction(deferred: false);
            _ = await Expect.FailReasonAsync(writer.Run(Events.Append<Movement>(stream, [new(2), new(3)], new Precondition.AtVersion(1))), StorageReason.Contended);
        }

        _ = await writer.Run(Events.Append<Movement>(stream, [new(-1)], new Precondition.AtVersion(1))).RunAsync(token);
        await using Store reader = await address.Open(Now).RunAsync(token);
        Seq<RecordedEvent<Movement>> history = await reader.Run(Events.Read<Movement>(stream)).RunAsync(token);
        Assert.Equal(Seq((1L, 1), (2L, -1)), history.Map(static row => (row.Version, row.Data.Delta)));
    }

    [Fact]
    public async Task AFailureOnTheSecondTagCannotLeaveAnEventOrSpendItsVersion() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = await fixtures.DatabaseAsync("tags.db");
        SqliteAddress address = new SqliteAddress(path).WithEvent<Movement>("movement");
        StreamKey stream = new(Guid.NewGuid());
        Seq<(string Kind, string Value)> tags = [("book", "west"), ("currency", "USD")];
        await using (Store writer = await address.Open(Now).RunAsync(token)) {
            _ = await writer.Run(Events.Append<Movement>(stream, [new(1)])).RunAsync(token);
            await using SqliteConnection external = path.Connection();
            await external.OpenAsync(token);
            await using SqliteCommand interrupt = new("""
                CREATE TRIGGER reject_second BEFORE INSERT ON _event_tags
                WHEN EXISTS (SELECT 1 FROM _event_tags)
                BEGIN SELECT RAISE(ABORT, 'interrupted'); END
                """, external);
            _ = await interrupt.ExecuteNonQueryAsync(token);
            _ = await Expect.FailReasonAsync(writer.Run(Events.Append<Movement>(stream, [new(2)], new Precondition.AtVersion(1), tags)), StorageReason.Invalid);
            await using SqliteCommand remaining = new("SELECT count(*) FROM _event_tags", external);
            Assert.Equal(0L, Assert.IsType<long>(await remaining.ExecuteScalarAsync(token)));
            await using SqliteCommand release = new("DROP TRIGGER reject_second", external);
            _ = await release.ExecuteNonQueryAsync(token);
        }

        await using Store reopened = await address.Open(Now).RunAsync(token);
        _ = await reopened.Run(Events.Append<Movement>(stream, [new(-2)], new Precondition.AtVersion(1), tags)).RunAsync(token);
        Seq<RecordedEvent<Movement>> history = await reopened.Run(Events.Read<Movement>(stream)).RunAsync(token);
        Assert.Equal(Seq((1L, 1), (2L, -2)), history.Map(static row => (row.Version, row.Data.Delta)));
        Assert.Equal(tags.Order(), history[^1].Tags.Order());
    }

    [Fact]
    public async Task AParameterChunkBoundaryCannotCollapseIdentityRowsOrMisattachTheirTags() {
        SqliteAddress address = new SqliteAddress(await fixtures.DatabaseAsync("events.db")).WithEvent<Movement>("movement");
        StreamKey stream = new(Guid.NewGuid());
        Seq<Movement> batch = toSeq(Enumerable.Range(1, 8193).Select(static n => new Movement(n)));
        StreamReceipt receipt;
        await using (Store store = await address.Open(Now).RunTestAsync()) {
            _ = await store.Run(Events.Append<Movement>(new StreamKey(Guid.NewGuid()), [new(-1)])).RunTestAsync();
            receipt = await store.Run(Events.Append(stream, batch, tags: [("batch", "all")])).RunTestAsync();
        }

        await using Store reader = await address.Open(Now).RunTestAsync();
        Seq<RecordedEvent<Movement>> log = await reader.Run(Events.Read<Movement>(tags: [("batch", "all")])).RunTestAsync();
        Assert.Equal(Enumerable.Range(1, batch.Count).Select(n => (stream, (long)n, n)), log.Map(static row => (row.Stream, row.Version, row.Data.Delta)));
        Assert.True(log.AsEnumerable().Zip(log.AsEnumerable().Skip(1)).All(static pair => pair.First.Sequence < pair.Second.Sequence));
        Assert.Equal(new StreamReceipt(stream, batch.Count, log[^1].Sequence), receipt);
    }
}
