using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Sqlite.Tests;

public sealed class QueueTests(Fixtures fixtures) {
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    private static readonly NodaTime.Duration s_minute = NodaTime.Duration.FromMinutes(1);
    private static readonly WorkerId s_worker = new("worker", 1, Instant.FromUnixTimeSeconds(1));
    private readonly FakeTimeProvider _clock = new();

    private IO<Instant> Now => IO.lift(() => _clock.GetUtcNow().ToInstant());

    [Fact]
    public async Task AtTheExpiryBoundaryOnlyTheReplacementWorkerCanAdvanceTheLastCheckpoint() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        SqliteAddress address = new(FilePath.From(Path.Join(folder.FullName, "jobs.db")).ThrowIfFail());
        Lease<int, int> stale;
        await using (Store owner = await address.Open(Now).RunAsync(token)) {
            _ = await owner.Run(Work.Enqueue("jobs", "one", 42, s_number, 3)).RunAsync(token);
            stale = Assert.Single(await owner.Run(Work.Lease("jobs", s_worker, s_minute, s_number, s_number)).RunAsync(token));
            Assert.Equal(LeaseOutcome.Applied, await owner.Run(stale.Checkpoint(7)).RunAsync(token));
        }

        await using Store recovered = await address.Open(Now).RunAsync(token);
        Op<Seq<Lease<int, int>>> claim = Work.Lease("jobs", s_worker with { ProcessId = 2 }, s_minute, s_number, s_number);
        _clock.Advance(TimeSpan.FromMinutes(1) - TimeSpan.FromTicks(1));
        Assert.Empty(await recovered.Run(claim).RunAsync(token));
        _clock.Advance(TimeSpan.FromTicks(1));
        Lease<int, int> fresh = Assert.Single(await recovered.Run(claim).RunAsync(token));
        Assert.Equal((stale.Id, 2, Some(7)), (fresh.Id, fresh.Attempt, fresh.Resume));
        Assert.True(fresh.Token.Fence > stale.Token.Fence);
        Assert.Equal(LeaseOutcome.Lost, await recovered.Run(stale.Checkpoint(9)).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, await recovered.Run(stale.Finish(new WorkOutcome.Complete())).RunAsync(token));
        Assert.Equal(LeaseOutcome.Applied, await recovered.Run(fresh.Finish(new WorkOutcome.Complete())).RunAsync(token));
        Assert.Equal(Some(7), Assert.Single(await recovered.Run(Work.Inspect("jobs", s_number, s_number)).RunAsync(token)).Checkpoint);
    }

    [Fact]
    public async Task CancellationWinsAgainstCompletionAndAnExpiredCancelledLeaseNeverReappears() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, s_number, 3)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "two", 2, s_number, 3)).RunAsync(token);
        Op<Seq<Lease<int, int>>> take = Work.Lease("jobs", s_worker, s_minute, s_number, s_number, 2);
        Seq<Lease<int, int>> leases = await store.Run(take).RunAsync(token);
        Assert.True(await store.Run(Work.Release("jobs", leases[0].Id, new ReleaseAction.Cancel())).RunAsync(token));
        Assert.True(await store.Run(Work.Release("jobs", leases[1].Id, new ReleaseAction.Cancel())).RunAsync(token));
        Assert.Equal(LeaseOutcome.Cancelled, await store.Run(leases[0].Finish(new WorkOutcome.Complete())).RunAsync(token));
        _clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Empty(await store.Run(take).RunAsync(token));
        Assert.Equal(Seq(WorkStatus.Cancelled, WorkStatus.Cancelled), (await store.Run(Work.Inspect("jobs", s_number, s_number)).RunAsync(token)).Map(static row => row.Status));
    }

    [Fact]
    public async Task DelaysAndPartitionsFilterBeforePriorityAndAnExhaustedRetryKeepsItsReason() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "b", 10, s_number, 1, priority: 10)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 9, s_number, 1, priority: 9, delay: s_minute)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 1, s_number, 1, priority: 1)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 3, s_number, 2, priority: 3)).RunAsync(token);
        Op<Seq<Lease<int, int>>> claim = Work.Lease("q", s_worker, s_minute, s_number, s_number, partition: "a");
        Lease<int, int> first = Assert.Single(await store.Run(claim).RunAsync(token));
        Assert.Equal(3, first.Data);
        _ = await store.Run(first.Finish(new WorkOutcome.Retry(s_minute, "busy"))).RunAsync(token);
        Assert.Equal(1, Assert.Single(await store.Run(claim).RunAsync(token)).Data);
        _clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Equal(9, Assert.Single(await store.Run(claim).RunAsync(token)).Data);
        Lease<int, int> retry = Assert.Single(await store.Run(claim).RunAsync(token));
        Assert.Equal(first.Id, retry.Id);
        _ = await store.Run(retry.Finish(new WorkOutcome.Retry(NodaTime.Duration.Zero, "full"))).RunAsync(token);
        WorkItem<int, int> item = Assert.Single(await store.Run(Work.Inspect("q", s_number, s_number, new WorkFilter(Id: first.Id))).RunAsync(token));
        Assert.Equal((WorkStatus.DeadLettered, 2, Some("full")), (item.Status, item.Attempts, item.Detail));
    }

    [Fact]
    public async Task RetentionCannotReleaseADeduplicationKeyBeforeItsWindowCloses() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress().Open(Now).RunAsync(token);
        Op<WriteOutcome<WorkId>> enqueue = Work.Enqueue("pay", "one", 1, s_number, 1, dedupe: new Dedupe("invoice", s_minute));
        WriteOutcome<WorkId> first = await store.Run(enqueue).RunAsync(token);
        Lease<int, int> lease = Assert.Single(await store.Run(Work.Lease("pay", s_worker, s_minute, s_number, s_number)).RunAsync(token));
        _ = await store.Run(lease.Finish(new WorkOutcome.Complete())).RunAsync(token);
        Retention retention = new(FinishedWork: NodaTime.Duration.FromSeconds(1));
        _clock.Advance(TimeSpan.FromSeconds(59));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Equal(new WriteOutcome<WorkId>(first.Value, true), await store.Run(enqueue).RunAsync(token));
        _clock.Advance(TimeSpan.FromSeconds(1));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Inspect, retention)).RunAsync(token);
        Assert.Equal(WorkStatus.Completed, Assert.Single(await store.Run(Work.Inspect("pay", s_number, s_number)).RunAsync(token)).Status);
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Empty(await store.Run(Work.Inspect("pay", s_number, s_number)).RunAsync(token));
        Assert.NotEqual(first.Value, (await store.Run(enqueue).RunAsync(token)).Value);
    }

    [Fact]
    public async Task TwoWorkersClaimDisjointJobsAndConcurrentSubmissionsKeepOneDeduplicationOwner() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        SqliteAddress address = new(FilePath.From(Path.Join(folder.FullName, "queue.db")).ThrowIfFail(), BusyTimeout: s_minute);
        await using Store one = await address.Open(Now).RunAsync(token);
        await using Store two = await address.Open(Now).RunAsync(token);
        Op<WriteOutcome<WorkId>> enqueue = Work.Enqueue("jobs", "one", 1, s_number, 3, dedupe: new Dedupe("shared"));
        TaskCompletionSource start = new(TaskCreationOptions.RunContinuationsAsynchronously);
        async Task<(WriteOutcome<WorkId> Submission, Seq<Lease<int, int>> Claims)> WorkAsync(Store store, int process) {
            await start.Task.WaitAsync(token);
            WriteOutcome<WorkId> submission = await store.Run(enqueue).RunAsync(token);
            return (submission, await store.Run(Work.Lease("jobs", s_worker with { ProcessId = process }, s_minute, s_number, s_number)).RunAsync(token));
        }
        WriteOutcome<WorkId> other = await one.Run(Work.Enqueue("jobs", "one", 2, s_number, 3)).RunAsync(token);
        Task<(WriteOutcome<WorkId> Submission, Seq<Lease<int, int>> Claims)> left = WorkAsync(one, 1);
        Task<(WriteOutcome<WorkId> Submission, Seq<Lease<int, int>> Claims)> right = WorkAsync(two, 2);
        start.SetResult();
        (WriteOutcome<WorkId> Submission, Seq<Lease<int, int>> Claims)[] results = await Task.WhenAll(left, right);
        _ = Assert.Single(results, static result => result.Submission.Deduplicated);
        Assert.Equal(results[0].Submission.Value, results[1].Submission.Value);
        Assert.Equal(new[] { other.Value, results[0].Submission.Value }.ToHashSet(), results.Select(static result => Assert.Single(result.Claims).Id).ToHashSet());
    }
}
