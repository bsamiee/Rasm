using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Contracts;

public abstract class QueueTests {
    protected static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();
    protected static readonly NodaTime.Duration s_minute = NodaTime.Duration.FromMinutes(1);
    protected static readonly WorkerId s_worker = new("worker", 1, Instant.FromUnixTimeSeconds(1));
    protected FakeTimeProvider Clock { get; } = new();

    protected IO<Instant> Now => IO.lift(() => Clock.GetUtcNow().ToInstant());

    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task CompetingSubmissionsCannotReplaceTheWinningPayloadOrResetItsAttemptBudget() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store one = await address.Open(Now).RunAsync(token);
        await using Store two = await address.Open(Now).RunAsync(token);
        async Task<(int Amount, WriteOutcome<WorkId> Job)> SubmitAsync(Store store, int amount)
            => (amount, await store.Run(Work.Enqueue("jobs", "one", amount, s_number, amount, dedupe: new Dedupe("invoice"))).RunAsync(token));

        var results = await Fixtures.TogetherAsync(() => SubmitAsync(one, 2), () => SubmitAsync(two, 7));
        var winner = Assert.Single(results, static result => !result.Job.Deduplicated);
        Assert.Equal(winner.Job.Value, Assert.Single(results, static result => result.Job.Deduplicated).Job.Value);
        await using Store reader = await address.Open(Now).RunAsync(token);
        WorkItem<int, int> item = Assert.Single(await reader.Run(Work.Inspect("jobs", s_number, s_number)).RunAsync(token));
        Assert.Equal((winner.Job.Value, winner.Amount, winner.Amount), (item.Id, item.Data, item.MaxAttempts));
    }

    [Fact]
    public async Task TwoWorkersCannotBothClaimTheLastJob() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store one = await address.Open(Now).RunAsync(token);
        await using Store two = await address.Open(Now).RunAsync(token);
        WorkId job = (await one.Run(Work.Enqueue("jobs", "one", 3, s_number, 2)).RunAsync(token)).Value;
        async Task<(WorkerId Worker, Seq<Lease<int, int>> Claims)> ClaimAsync(Store store, WorkerId worker)
            => (worker, await store.Run(Work.Lease("jobs", worker, s_minute, s_number, s_number)).RunAsync(token));

        var results = await Fixtures.TogetherAsync(() => ClaimAsync(one, s_worker), () => ClaimAsync(two, s_worker with { ProcessId = 2 }));
        var owner = Assert.Single(results, static result => !result.Claims.IsEmpty);
        Assert.Equal(job, Assert.Single(owner.Claims).Id);
        WorkItem<int, int> held = Assert.Single(await two.Run(Work.Inspect("jobs", s_number, s_number)).RunAsync(token));
        Assert.Equal((job, Some(owner.Worker), 1), (held.Id, held.Owner, held.Attempts));
    }

    [Fact]
    public async Task CancellationWinsAgainstCompletionAndAnExpiredCancelledLeaseNeverReappears() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, s_number, 3)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "two", 2, s_number, 3)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> take = Work.Lease("jobs", s_worker, s_minute, s_number, s_number, 2);
        Seq<Lease<int, int>> leases = await store.Run(take).RunAsync(token);
        Assert.True(await store.Run(Work.Release("jobs", leases[0].Id, new ReleaseAction.Cancel())).RunAsync(token));
        Assert.True(await store.Run(Work.Release("jobs", leases[1].Id, new ReleaseAction.Cancel())).RunAsync(token));
        Assert.Equal(LeaseOutcome.Cancelled, await store.Run(leases[0].Finish(new WorkOutcome.Complete())).RunAsync(token));
        Clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Empty(await store.Run(take).RunAsync(token));
        Assert.Equal(Seq(WorkStatus.Cancelled, WorkStatus.Cancelled), (await store.Run(Work.Inspect("jobs", s_number, s_number)).RunAsync(token)).Map(static row => row.Status));
    }

    [Fact]
    public async Task DelaysAndPartitionsFilterBeforePriorityAndAnExhaustedRetryKeepsItsReason() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "b", 10, s_number, 1, priority: 10)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 9, s_number, 1, priority: 9, delay: s_minute)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 1, s_number, 1, priority: 1)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 3, s_number, 2, priority: 3)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("q", s_worker, s_minute, s_number, s_number, partition: "a");
        Lease<int, int> first = Assert.Single(await store.Run(claim).RunAsync(token));
        Assert.Equal(3, first.Data);
        Assert.Equal(LeaseOutcome.Applied, await store.Run(first.Finish(new WorkOutcome.Retry(s_minute, "busy"))).RunAsync(token));
        WorkItem<int, int> waiting = Assert.Single(await store.Run(Work.Inspect("q", s_number, s_number, new WorkFilter(Id: first.Id))).RunAsync(token));
        Assert.Equal((WorkStatus.Ready, 3, Clock.GetUtcNow().AddMinutes(1).ToInstant(), Some("busy")), (waiting.Status, waiting.Priority, waiting.VisibleAt, waiting.Detail));
        Assert.Equal(1, Assert.Single(await store.Run(claim).RunAsync(token)).Data);
        Clock.Advance(TimeSpan.FromMinutes(1));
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
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Operation<WriteOutcome<WorkId>> enqueue = Work.Enqueue("pay", "one", 1, s_number, 1, dedupe: new Dedupe("invoice", s_minute));
        WriteOutcome<WorkId> first = await store.Run(enqueue).RunAsync(token);
        Lease<int, int> lease = Assert.Single(await store.Run(Work.Lease("pay", s_worker, s_minute, s_number, s_number)).RunAsync(token));
        _ = await store.Run(lease.Finish(new WorkOutcome.Complete())).RunAsync(token);
        Retention retention = new(FinishedWork: NodaTime.Duration.FromSeconds(1));
        Clock.Advance(TimeSpan.FromSeconds(59));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Equal(new WriteOutcome<WorkId>(first.Value, true), await store.Run(enqueue).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Inspect, retention)).RunAsync(token);
        Assert.Equal(WorkStatus.Completed, Assert.Single(await store.Run(Work.Inspect("pay", s_number, s_number)).RunAsync(token)).Status);
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Empty(await store.Run(Work.Inspect("pay", s_number, s_number)).RunAsync(token));
        Assert.NotEqual(first.Value, (await store.Run(enqueue).RunAsync(token)).Value);
    }

    [Fact]
    public async Task AtTheExpiryBoundaryOnlyTheReplacementWorkerCanAdvanceTheLastCheckpoint() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        Lease<int, int> stale;
        await using (Store owner = await address.Open(Now).RunAsync(token)) {
            _ = await owner.Run(Work.Enqueue("jobs", "one", 42, s_number, 3)).RunAsync(token);
            stale = Assert.Single(await owner.Run(Work.Lease("jobs", s_worker, s_minute, s_number, s_number)).RunAsync(token));
            Assert.Equal(LeaseOutcome.Applied, await owner.Run(stale.Checkpoint(7)).RunAsync(token));
        }

        await using Store recovered = await address.Open(Now).RunAsync(token);
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("jobs", s_worker with { ProcessId = 2 }, s_minute, s_number, s_number);
        Clock.Advance(TimeSpan.FromMinutes(1) - TimeSpan.FromMicroseconds(1));
        Assert.Empty(await recovered.Run(claim).RunAsync(token));
        Clock.Advance(TimeSpan.FromMicroseconds(1));
        Assert.Equal(LeaseOutcome.Lost, await recovered.Run(stale.Renew(s_minute)).RunAsync(token));
        Lease<int, int> fresh = Assert.Single(await recovered.Run(claim).RunAsync(token));
        Assert.Equal((stale.Id, 2, Some(7)), (fresh.Id, fresh.Attempt, fresh.Resume));
        Assert.True(fresh.Token.Fence > stale.Token.Fence);
        Lease<int, int> wrongToken = fresh with { Token = fresh.Token with { Token = stale.Token.Token } };
        Lease<int, int> wrongFence = fresh with { Token = fresh.Token with { Fence = stale.Token.Fence } };
        Assert.Equal(LeaseOutcome.Lost, await recovered.Run(wrongToken.Finish(new WorkOutcome.Complete())).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, await recovered.Run(wrongFence.Checkpoint(11)).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, await recovered.Run(stale.Checkpoint(9)).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, await recovered.Run(stale.Finish(new WorkOutcome.Complete())).RunAsync(token));
        Assert.Equal(LeaseOutcome.Applied, await recovered.Run(fresh.Finish(new WorkOutcome.Complete())).RunAsync(token));
        Assert.Equal(Some(7), Assert.Single(await recovered.Run(Work.Inspect("jobs", s_number, s_number)).RunAsync(token)).Checkpoint);
    }

    [Fact]
    public async Task AHeartbeatMovesTheReclaimBoundaryAndAFencedWorkerCannotFinish() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, s_number, 2)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("jobs", s_worker, s_minute, s_number, s_number);
        Lease<int, int> lease = Assert.Single(await store.Run(claim).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(45));
        Assert.Equal(LeaseOutcome.Applied, await store.Run(lease.Renew(s_minute)).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(15));
        Assert.Empty(await store.Run(claim).RunAsync(token));

        NodaTime.Duration silence = NodaTime.Duration.FromSeconds(16);
        Operation<bool> reclaim = Work.Release("jobs", lease.Id, new ReleaseAction.Reclaim(silence));
        Operation<Seq<WorkItem<int, int>>> stale = Work.Inspect("jobs", s_number, s_number, new WorkFilter(Status: WorkStatus.Leased, StaleAfter: silence));
        Assert.Empty(await store.Run(stale).RunAsync(token));
        Assert.False(await store.Run(reclaim).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        Assert.Equal(lease.Id, Assert.Single(await store.Run(stale).RunAsync(token)).Id);
        Assert.True(await store.Run(reclaim).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, await store.Run(lease.Finish(new WorkOutcome.Complete())).RunAsync(token));
        Assert.Equal(2, Assert.Single(await store.Run(claim).RunAsync(token)).Attempt);
    }

    [Fact]
    public async Task RequeueRestartsTheAttemptBudgetWithoutDiscardingTheCheckpointOrBypassingDelay() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, s_number, 1)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> take = Work.Lease("jobs", s_worker, s_minute, s_number, s_number);
        Lease<int, int> lease = Assert.Single(await store.Run(take).RunAsync(token));
        Operation<bool> requeue = Work.Release("jobs", lease.Id, new ReleaseAction.Requeue(s_minute));
        Assert.False(await store.Run(requeue).RunAsync(token));
        Assert.Equal(LeaseOutcome.Applied, await store.Run(lease.Checkpoint(17)).RunAsync(token));
        Assert.Equal(LeaseOutcome.Applied, await store.Run(lease.Finish(new WorkOutcome.DeadLetter("offline"))).RunAsync(token));
        Assert.True(await store.Run(requeue).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(59));
        Assert.Empty(await store.Run(take).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        Lease<int, int> resumed = Assert.Single(await store.Run(take).RunAsync(token));
        Assert.Equal((lease.Id, 1, Some(17)), (resumed.Id, resumed.Attempt, resumed.Resume));
        Assert.Equal(LeaseOutcome.Lost, await store.Run(lease.Finish(new WorkOutcome.Complete())).RunAsync(token));
        Assert.Equal(LeaseOutcome.Applied, await store.Run(resumed.Finish(new WorkOutcome.Cancel())).RunAsync(token));
        Assert.Equal(WorkStatus.Cancelled, Assert.Single(await store.Run(Work.Inspect("jobs", s_number, s_number)).RunAsync(token)).Status);
    }

    [Fact]
    public async Task StatusChangesBehindACursorCannotHideTheNextReadyJob() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Operation<WriteOutcome<WorkId>> enqueue = Work.Enqueue("jobs", "one", 4, s_number, 1);
        WorkId first = (await store.Run(enqueue).RunAsync(token)).Value;
        Clock.Advance(TimeSpan.FromSeconds(1));
        WorkId second = (await store.Run(enqueue).RunAsync(token)).Value;
        WorkFilter page = new(Status: WorkStatus.Ready, Limit: 1);
        WorkItem<int, int> cursor = Assert.Single(await store.Run(Work.Inspect("jobs", s_number, s_number, page)).RunAsync(token));
        Assert.Equal(first, cursor.Id);
        Assert.True(await store.Run(Work.Release("jobs", first, new ReleaseAction.Cancel())).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        WorkId third = (await store.Run(enqueue).RunAsync(token)).Value;
        Assert.Equal(second, Assert.Single(await store.Run(Work.Inspect("jobs", s_number, s_number, page with { After = first })).RunAsync(token)).Id);
        Assert.Equal(third, Assert.Single(await store.Run(Work.Inspect("jobs", s_number, s_number, page with { After = second })).RunAsync(token)).Id);
    }
}

public abstract class LocalQueueTests : QueueTests {
    [Fact]
    public async Task AFailedDecodeInsideATransactionCannotSpendTheOnlyDeliveryAttempt() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        WriteOutcome<WorkId> submitted = await store.Run(Work.Enqueue("jobs", "one", 42, s_number, 1)).RunAsync(token);
        StoreCodec<int> wrong = StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
        Operation<Seq<Lease<int, int>>> attempt = Work.Lease("jobs", s_worker, s_minute, wrong, s_number).In(new Scope.WriteTransaction());
        _ = await Expect.FailReasonAsync(store.Run(attempt), DataReason.Unreadable);

        Lease<int, int> delivery = Assert.Single(await store.Run(Work.Lease("jobs", s_worker, s_minute, s_number, s_number)).RunAsync(token));
        Assert.Equal((submitted.Value, 1), (delivery.Id, delivery.Attempt));
    }
}
