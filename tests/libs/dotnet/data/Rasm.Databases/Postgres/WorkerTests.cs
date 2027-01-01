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
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    private static readonly NodaTime.Duration s_term = NodaTime.Duration.FromMinutes(1);
    private static readonly WorkerId s_first = new("first", 1, Instant.FromUnixTimeSeconds(0));
    private static readonly WorkerId s_second = s_first with { Host = "second" };

    [Fact(Timeout = 60_000)]
    public async Task ASecondWorkerSkipsLockedJobsWithoutWaitingOrReorderingTheRemainingPriorities() {
        (string _, PostgresAddress address) = await cluster.DatabaseAsync();
        FakeClock clock = new(PostgresCluster.Start);
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store first = await address.Open(now).RunTestAsync();
        await using Store second = await address.Open(now).RunTestAsync();
        _ = await first.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunTestAsync();
        _ = await first.Run(Work.Enqueue("render", "frames", 1, s_number, 2, priority: 8, delay: s_term)).RunTestAsync();
        clock.Advance(s_term / 2);
        _ = await first.Run(Work.Enqueue("render", "frames", 2, s_number, 2, priority: 8)).RunTestAsync();
        _ = await first.Run(Work.Enqueue("render", "frames", 3, s_number, 2, priority: -1)).RunTestAsync();
        _ = await first.Run(Work.Enqueue("render", "frames", 4, s_number, 2, priority: 3)).RunTestAsync();
        clock.Advance(s_term / 2);

        (Seq<Lease<int, int>> held, Seq<Lease<int, int>> free) = await first.Run(Operation.Transaction(transaction =>
            from claimed in transaction.Run(Work.Lease("render", s_first, s_term, s_number, s_number, 2))
            from remaining in second.Run(Work.Lease("render", s_second, s_term, s_number, s_number, 4))
            select (claimed, remaining))).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([2, 1], held.Select(static lease => lease.Data));
        Assert.Equal([4, 3], free.Select(static lease => lease.Data));
        Assert.Distinct((held + free).Select(static lease => lease.Id));
    }

    [Fact]
    public async Task ARowLockMakesRenewalBusyWithoutForfeitingTheLeaseOrApplyingACancellation() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.DatabaseAsync();
        string bounded = new NpgsqlConnectionStringBuilder(direct) { Options = "-c lock_timeout=100ms" }.ConnectionString;
        await using Store store = await (address with { Connections = new PostgresConnections(bounded) }).ReconciledAsync(PostgresCluster.Now);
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
        (string _, PostgresAddress address) = await cluster.DatabaseAsync();
        FakeClock clock = new(PostgresCluster.Start);
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store first = await address.Open(now).RunTestAsync();
        await using Store second = await address.Open(now).RunTestAsync();
        _ = await first.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunTestAsync();
        Operation<Revision> take = KeyValue.Set("locks", "frame", 1, s_number, Some<Precondition>(new Precondition.Absent()), s_term);
        Revision original = await first.Run(take).RunTestAsync();
        _ = await Expect.FailReasonAsync(second.Run(take), StorageReason.Taken);
        clock.Advance(s_term);
        Revision renewed = await second.Run(take).RunTestAsync();
        _ = await second.Run(KeyValue.Remove("locks", "frame", Some<Precondition>(new Precondition.Matching(renewed)))).RunTestAsync();
        clock.Reset(PostgresCluster.Start);
        _ = await second.Run(take).RunTestAsync();
        _ = await Expect.FailReasonAsync(first.Run(KeyValue.Remove("locks", "frame", Some<Precondition>(new Precondition.Matching(original)))), StorageReason.Conflict);
        _ = await Expect.FailReasonAsync(first.Run(take), StorageReason.Taken);
    }

    [Fact(Timeout = 60_000)]
    public async Task CancellingAfterEnqueueRollsBackTheJobAndReleasesItsDedupeKey() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.DatabaseAsync();
        await using Store store = await address.ReconciledAsync(PostgresCluster.Now);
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
        Assert.False(retry.Deduplicated);
        Assert.NotEqual(await written.Task.WaitAsync(token), retry.Value);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand rows = db.CreateCommand("SELECT count(*) FROM store.work");
        Assert.Equal(1L, await rows.ExecuteScalarAsync(token));
    }
}
