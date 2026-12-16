using NodaTime;
using NodaTime.Testing;
using Npgsql;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Server.Tests;

[Collection(typeof(PostgresCollection))]
public sealed class WorkerTests(PostgresCluster cluster) {
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    private static readonly NodaTime.Duration s_term = NodaTime.Duration.FromMinutes(1);
    private static readonly WorkerId s_first = new("first", 1, Instant.FromUnixTimeSeconds(0));
    private static readonly WorkerId s_second = s_first with { Host = "second" };

    [Fact(Timeout = 60_000)]
    public async Task ASecondWorkerSkipsLockedJobsWithoutWaitingOrReorderingTheRemainingPriorities() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token);
        await using Store first = await address.Open(PostgresCluster.Now).RunAsync(token);
        await using Store second = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await first.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        int[] priorities = [2, -1, 8, 3, 0];
        await Task.WhenAll(priorities.Select(priority =>
            first.Run(Work.Enqueue("render", "frames", priority, s_number, 2, priority)).RunAsync(token).AsTask()));

        var (held, free) = await first.Run(Op.Transaction(transaction =>
            from claimed in transaction.Run(Work.Lease("render", s_first, s_term, s_number, s_number, 2))
            from remaining in second.Run(Work.Lease("render", s_second, s_term, s_number, s_number, priorities.Length))
            select (claimed, remaining))).RunAsync(token);
        Assert.Equal(2, held.Count);
        Assert.Equal(priorities.OrderDescending(), held.Concat(free).Select(static lease => lease.Data));
        Assert.Distinct(held.Concat(free).Select(static lease => lease.Id));
    }

    [Fact]
    public async Task AReclaimedLeaseResumesAtTheLastCheckpointAndFencesEveryLateAction() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token);
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store first = await address.Open(now).RunAsync(token);
        await using Store second = await address.Open(now).RunAsync(token);
        _ = await first.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await first.Run(Work.Enqueue("render", "frames", 12, s_number, 2)).RunAsync(token);
        var old = Assert.Single(await first.Run(Work.Lease("render", s_first, s_term, s_number, s_number)).RunAsync(token));
        _ = await first.Run(old.Checkpoint(7)).RunAsync(token);
        clock.Reset(old.ExpiresAt);
        var next = Assert.Single(await second.Run(Work.Lease("render", s_second, s_term, s_number, s_number)).RunAsync(token));
        Assert.Equal(old.Id, next.Id);
        Assert.True(next.Token.Fence > old.Token.Fence);
        Assert.Equal(Some(7), next.Resume);
        Assert.Equal(LeaseOutcome.Lost, await first.Run(old.Renew(s_term)).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, await first.Run(old.Checkpoint(11)).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, await first.Run(old.Finish(new WorkOutcome.Complete())).RunAsync(token));
        _ = await second.Run(next.Finish(new WorkOutcome.Retry(NodaTime.Duration.Zero, "interrupted"))).RunAsync(token);
        var exhausted = Assert.Single(await first.Run(Work.Inspect("render", s_number, s_number)).RunAsync(token));
        Assert.Equal((WorkStatus.DeadLettered, Some(7), Some("interrupted")), (exhausted.Status, exhausted.Checkpoint, exhausted.Detail));
    }

    [Fact]
    public async Task ACancellationRequestSurvivesALostWorkerWithoutRedeliveringItsJob() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token);
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        await using Store store = await address.Open(IO.lift(clock.GetCurrentInstant)).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        var queued = await store.Run(Work.Enqueue("render", "frames", 12, s_number, 3)).RunAsync(token);
        var lease = Assert.Single(await store.Run(Work.Lease("render", s_first, s_term, s_number, s_number)).RunAsync(token));
        _ = await store.Run(Work.Release("render", queued.Value, new ReleaseAction.Cancel())).RunAsync(token);
        Assert.Equal(LeaseOutcome.Cancelled, await store.Run(lease.Renew(s_term)).RunAsync(token));
        clock.Advance(s_term + s_term);
        Assert.Empty(await store.Run(Work.Lease("render", s_second, s_term, s_number, s_number)).RunAsync(token));
        Assert.Equal(WorkStatus.Cancelled, Assert.Single(await store.Run(Work.Inspect("render", s_number, s_number)).RunAsync(token)).Status);
    }

    [Fact]
    public async Task AnExpiredLockCannotBeReleasedByItsOldOwnerEvenWhenTheClockRepeats() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token);
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using Store first = await address.Open(now).RunAsync(token);
        await using Store second = await address.Open(now).RunAsync(token);
        _ = await first.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Op<Revision> take = KeyValue.Set("locks", "frame", 1, s_number, Some<Precondition>(new Precondition.Absent()), s_term);
        Revision original = await first.Run(take).RunAsync(token);
        await Expect.FailReasonAsync(second.Run(take), DataReason.Taken);
        clock.Advance(s_term);
        Revision renewed = await second.Run(take).RunAsync(token);
        _ = await second.Run(KeyValue.Remove("locks", "frame", Some<Precondition>(new Precondition.Matching(renewed)))).RunAsync(token);
        clock.Advance(-s_term);
        _ = await second.Run(take).RunAsync(token);
        await Expect.FailReasonAsync(first.Run(KeyValue.Remove("locks", "frame", Some<Precondition>(new Precondition.Matching(original)))), DataReason.Conflict);
        await Expect.FailReasonAsync(first.Run(take), DataReason.Taken);
    }

    [Fact(Timeout = 60_000)]
    public async Task CancellingAfterEnqueueRollsBackTheJobAndReleasesItsDedupeKey() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (direct, address) = await cluster.DatabaseAsync(token);
        await using Store store = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        using CancellationTokenSource cancel = CancellationTokenSource.CreateLinkedTokenSource(token);
        Op<WriteOutcome<WorkId>> enqueue = Work.Enqueue("render", "frames", 12, s_number, 3, dedupe: new Dedupe("shot"));
        TaskCompletionSource<WorkId> written = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Unit> hold = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<Unit> pending = store.Run(Op.Transaction(transaction =>
            from item in transaction.Run(enqueue)
            from announced in IO.lift(() => written.SetResult(item.Value))
            from blocked in IO.liftAsync(env => hold.Task.WaitAsync(env.Token))
            select blocked)).RunAsync(cancel.Token).AsTask();
        await Task.WhenAny(written.Task, pending).WaitAsync(token);
        await cancel.CancelAsync();
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => pending);
        WriteOutcome<WorkId> retry = await store.Run(enqueue).RunAsync(token);
        Assert.NotEqual(await written.Task.WaitAsync(token), retry.Value);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand rows = db.CreateCommand("SELECT count(*) FROM store.work");
        Assert.Equal(1L, await rows.ExecuteScalarAsync(token));
    }
}
