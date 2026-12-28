using NodaTime;
using NodaTime.Testing;
using Npgsql;
using Rasm.Databases.Postgres;
using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Databases.Tests.Postgres;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class WorkerTests(PostgresCluster cluster) {
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUtc(2026, 1, 1, 0, 0));
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    private static readonly NodaTime.Duration s_term = NodaTime.Duration.FromMinutes(1);
    private static readonly WorkerId s_first = new("first", 1, Instant.FromUnixTimeSeconds(0));
    private static readonly WorkerId s_second = s_first with { Host = "second" };

    [Fact(Timeout = 60_000)]
    public async Task ASecondWorkerSkipsLockedJobsWithoutWaitingOrReorderingTheRemainingPriorities() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.DatabaseAsync(token);
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store first = await address.Open(now).RunAsync(token);
        await using Store second = await address.Open(now).RunAsync(token);
        _ = await first.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await first.Run(Work.Enqueue("render", "frames", 1, s_number, 2, priority: 8, delay: s_term)).RunAsync(token);
        clock.Advance(s_term / 2);
        _ = await first.Run(Work.Enqueue("render", "frames", 2, s_number, 2, priority: 8)).RunAsync(token);
        _ = await first.Run(Work.Enqueue("render", "frames", 3, s_number, 2, priority: -1)).RunAsync(token);
        _ = await first.Run(Work.Enqueue("render", "frames", 4, s_number, 2, priority: 3)).RunAsync(token);
        clock.Advance(s_term / 2);

        (Seq<Lease<int, int>> held, Seq<Lease<int, int>> free) = await first.Run(Operation.Transaction(transaction =>
            from claimed in transaction.Run(Work.Lease("render", s_first, s_term, s_number, s_number, 2))
            from remaining in second.Run(Work.Lease("render", s_second, s_term, s_number, s_number, 4))
            select (claimed, remaining))).RunAsync(token);
        Assert.Equal([2, 1], held.Select(static lease => lease.Data));
        Assert.Equal([4, 3], free.Select(static lease => lease.Data));
        Assert.Distinct((held + free).Select(static lease => lease.Id));
    }

    [Fact]
    public async Task ARowLockMakesRenewalBusyWithoutForfeitingTheLeaseOrApplyingACancellation() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.DatabaseAsync(token);
        string bounded = new NpgsqlConnectionStringBuilder(direct) { Options = "-c lock_timeout=100ms" }.ConnectionString;
        await using Store store = await (address with { Connections = new PostgresConnections(bounded) }).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("render", "frames", 3, s_number, 2)).RunAsync(token);
        Lease<int, int> lease = Assert.Single(await store.Run(Work.Lease("render", s_first, s_term, s_number, s_number)).RunAsync(token));
        await using NpgsqlConnection connection = new(direct);
        await connection.OpenAsync(token);
        await using NpgsqlTransaction holder = await connection.BeginTransactionAsync(token);
        await using NpgsqlCommand acquire = new("""SELECT 1 FROM store.work WHERE "Id" = $1 FOR UPDATE""", connection, holder);
        acquire.Parameters.Add(new NpgsqlParameter<Guid> { TypedValue = lease.Id });
        Assert.Equal(1, await acquire.ExecuteScalarAsync(token));
        Assert.Equal(LeaseOutcome.Busy, (await store.Run(lease.Renew(s_term)).RunAsync(token)).Outcome);
        _ = await Expect.FailReasonAsync(store.Run(Work.Release("render", lease.Id, new ReleaseAction.Cancel())), StorageReason.Contended);
        await holder.RollbackAsync(token);
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(lease.Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
    }

    [Fact]
    public async Task AnExpiredLockCannotBeReleasedByItsOldOwnerEvenWhenTheClockRepeats() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.DatabaseAsync(token);
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store first = await address.Open(now).RunAsync(token);
        await using Store second = await address.Open(now).RunAsync(token);
        _ = await first.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Operation<Revision> take = KeyValue.Set("locks", "frame", 1, s_number, Some<Precondition>(new Precondition.Absent()), s_term);
        Revision original = await first.Run(take).RunAsync(token);
        _ = await Expect.FailReasonAsync(second.Run(take), StorageReason.Taken);
        clock.Advance(s_term);
        Revision renewed = await second.Run(take).RunAsync(token);
        _ = await second.Run(KeyValue.Remove("locks", "frame", Some<Precondition>(new Precondition.Matching(renewed)))).RunAsync(token);
        clock.Reset(Instant.FromUtc(2026, 1, 1, 0, 0));
        _ = await second.Run(take).RunAsync(token);
        _ = await Expect.FailReasonAsync(first.Run(KeyValue.Remove("locks", "frame", Some<Precondition>(new Precondition.Matching(original)))), StorageReason.Conflict);
        _ = await Expect.FailReasonAsync(first.Run(take), StorageReason.Taken);
    }

    [Fact(Timeout = 60_000)]
    public async Task CancellingAfterEnqueueRollsBackTheJobAndReleasesItsDedupeKey() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.DatabaseAsync(token);
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        using CancellationTokenSource cancel = CancellationTokenSource.CreateLinkedTokenSource(token);
        Operation<WriteOutcome<Guid>> enqueue = Work.Enqueue("render", "frames", 12, s_number, 3, dedupe: new Dedupe("shot"));
        TaskCompletionSource<Guid> written = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Unit> hold = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<Unit> pending = store.Run(Operation.Transaction(transaction =>
            from item in transaction.Run(enqueue)
            from announced in IO.lift(() => written.SetResult(item.Value))
            from blocked in IO.liftAsync(env => hold.Task.WaitAsync(env.Token))
            select blocked)).RunAsync(cancel.Token).AsTask();
        Assert.Same(written.Task, await Task.WhenAny(written.Task, pending).WaitAsync(token));
        await cancel.CancelAsync();
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => pending.WaitAsync(token));
        WriteOutcome<Guid> retry = await store.Run(enqueue).RunAsync(token);
        _ = Assert.IsType<WriteOutcome<Guid>.Created>(retry);
        Assert.NotEqual(await written.Task.WaitAsync(token), retry.Value);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand rows = db.CreateCommand("SELECT count(*) FROM store.work");
        Assert.Equal(1L, await rows.ExecuteScalarAsync(token));
    }
}
