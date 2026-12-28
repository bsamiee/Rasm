using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Contracts;

// --- [TESTS] ---------------------------------------------------------------------------

public abstract class QueueTests {
    protected static StoreCodec<int> Number { get; } = new StoreCodec<int>.MsgPack();
    protected static NodaTime.Duration Minute { get; } = NodaTime.Duration.FromMinutes(1);
    protected static WorkerId Worker { get; } = new("worker", 1, Instant.FromUnixTimeSeconds(1));
    protected FakeTimeProvider Clock { get; } = new();

    protected IO<Instant> Now => IO.lift(Clock.GetCurrentInstant);

    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task CompetingSubmissionsCannotReplaceTheWinningPayloadOrResetItsAttemptBudget() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store one = await address.Open(Now).RunAsync(token);
        await using Store two = await address.Open(Now).RunAsync(token);
        async Task<(int Amount, WriteOutcome<Guid> Job)> SubmitAsync(Store store, int amount)
            => (amount, await store.Run(Work.Enqueue("jobs", "one", amount, Number, amount, dedupe: new Dedupe("invoice"))).RunAsync(token));

        (int Amount, WriteOutcome<Guid> Job)[] results = await Fixtures.TogetherAsync(() => SubmitAsync(one, 2), () => SubmitAsync(two, 7));
        (int winningAmount, WriteOutcome<Guid> winner) = Assert.Single(results, static result => result.Job is WriteOutcome<Guid>.Created);
        Assert.Equal(winner.Value, Assert.Single(results, static result => result.Job is WriteOutcome<Guid>.Deduplicated).Job.Value);
        await using Store reader = await address.Open(Now).RunAsync(token);
        WorkItem<int, int> item = Assert.Single(await reader.Run(Work.Inspect("jobs", Number, Number)).RunAsync(token));
        Assert.Equal((winner.Value, winningAmount, winningAmount), (item.Id, item.Data, item.MaxAttempts));
    }

    [Fact]
    public async Task ADedupeKeyIsReservedOnlyInsideItsOwnPartition() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await (await AddressAsync()).Open(Now).RunAsync(token);
        Dedupe key = new("invoice");
        Guid west = (await store.Run(Work.Enqueue("jobs", "west", 17, Number, 1, dedupe: key)).RunAsync(token)).Value;
        WriteOutcome<Guid> east = await store.Run(Work.Enqueue("jobs", "east", 4, Number, 1, dedupe: key)).RunAsync(token);
        Assert.NotEqual(west, Assert.IsType<WriteOutcome<Guid>.Created>(east).Value);
        Seq<Lease<int, int>> claims = await store.Run(Work.Lease("jobs", Worker, Minute, Number, Number, 2)).RunAsync(token);
        Assert.Equal([("east", 4), ("west", 17)], claims.Select(static job => (job.Partition, job.Data)).OrderBy(static row => row.Partition, StringComparer.Ordinal));
    }

    [Fact]
    public async Task TwoWorkersCannotBothClaimTheLastJob() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store one = await address.Open(Now).RunAsync(token);
        await using Store two = await address.Open(Now).RunAsync(token);
        Guid job = (await one.Run(Work.Enqueue("jobs", "one", 3, Number, 2)).RunAsync(token)).Value;
        async Task<(WorkerId Worker, Seq<Lease<int, int>> Claims)> ClaimAsync(Store store, WorkerId worker)
            => (worker, await store.Run(Work.Lease("jobs", worker, Minute, Number, Number)).RunAsync(token));

        (WorkerId Worker, Seq<Lease<int, int>> Claims)[] results = await Fixtures.TogetherAsync(
            () => ClaimAsync(one, Worker), () => ClaimAsync(two, Worker with { ProcessId = 2 }));
        (WorkerId owner, Seq<Lease<int, int>> claims) = Assert.Single(results, static result => !result.Claims.IsEmpty);
        Assert.Equal(job, Assert.Single(claims).Id);
        WorkItem<int, int> held = Assert.Single(await two.Run(Work.Inspect("jobs", Number, Number)).RunAsync(token));
        Assert.Equal((job, Some(owner), 1), (held.Id, held.Owner, held.Attempts));
    }

    [Fact]
    public async Task CancellationWinsAgainstCompletionAndAnExpiredCancelledLeaseNeverReappears() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 3)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "two", 2, Number, 3)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> take = Work.Lease("jobs", Worker, Minute, Number, Number, 2);
        Seq<Lease<int, int>> leases = await store.Run(take).RunAsync(token);
        Assert.True(await store.Run(Work.Release("jobs", leases[0].Id, new ReleaseAction.Cancel())).RunAsync(token));
        Assert.True(await store.Run(Work.Release("jobs", leases[1].Id, new ReleaseAction.Cancel())).RunAsync(token));
        Assert.Equal(LeaseOutcome.Cancelled, (await store.Run(leases[0].Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
        Clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Empty(await store.Run(take).RunAsync(token));
        Assert.Equal(Seq(WorkStatus.Cancelled, WorkStatus.Cancelled), (await store.Run(Work.Inspect("jobs", Number, Number)).RunAsync(token)).Map(static row => row.Status));
    }

    [Fact]
    public async Task DelaysAndPartitionsFilterBeforePriorityAndAnExhaustedRetryKeepsItsReason() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "b", 10, Number, 1, priority: 10)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 9, Number, 1, priority: 9, delay: Minute)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 1, Number, 1, priority: 1)).RunAsync(token);
        _ = await store.Run(Work.Enqueue("q", "a", 3, Number, 2, priority: 3)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("q", Worker, Minute, Number, Number, partition: "a");
        Lease<int, int> first = Assert.Single(await store.Run(claim).RunAsync(token));
        Assert.Equal(3, first.Data);
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(first.Finish(WorkOutcome.Retry(Minute, "busy"))).RunAsync(token)).Outcome);
        WorkItem<int, int> waiting = Assert.Single(await store.Run(Work.Inspect("q", Number, Number, new WorkFilter(Id: first.Id))).RunAsync(token));
        Assert.Equal((WorkStatus.Ready, 3, Clock.GetUtcNow().AddMinutes(1).ToInstant(), Some("busy")), (waiting.Status, waiting.Priority, waiting.VisibleAt, waiting.Detail));
        Assert.Equal(1, Assert.Single(await store.Run(claim).RunAsync(token)).Data);
        Clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Equal(9, Assert.Single(await store.Run(claim).RunAsync(token)).Data);
        Lease<int, int> retry = Assert.Single(await store.Run(claim).RunAsync(token));
        Assert.Equal(first.Id, retry.Id);
        _ = await store.Run(retry.Finish(WorkOutcome.Retry(NodaTime.Duration.Zero, "full"))).RunAsync(token);
        WorkItem<int, int> item = Assert.Single(await store.Run(Work.Inspect("q", Number, Number, new WorkFilter(Id: first.Id))).RunAsync(token));
        Assert.Equal((WorkStatus.DeadLettered, 2, Some("full")), (item.Status, item.Attempts, item.Detail));
    }

    [Fact]
    public async Task APriorityGivenWhileWaitingDecidesTheNextClaimAndLeavesFinishedWorkAlone() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await (await AddressAsync()).Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 2, priority: 1)).RunAsync(token);
        Guid urgent = (await store.Run(Work.Enqueue("jobs", "one", 2, Number, 2)).RunAsync(token)).Value;
        Operation<bool> front = Work.Release("jobs", urgent, new ReleaseAction.Prioritize(2));
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("jobs", Worker, Minute, Number, Number);
        Assert.True(await store.Run(front).RunAsync(token));
        Lease<int, int> first = Assert.Single(await store.Run(claim).RunAsync(token));
        Assert.Equal((urgent, 2), (first.Id, first.Data));
        Assert.True(await store.Run(front).RunAsync(token));
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(first.Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
        Assert.False(await store.Run(front).RunAsync(token));
        Assert.Equal(1, Assert.Single(await store.Run(claim).RunAsync(token)).Data);
    }

    [Fact]
    public async Task WorkGivenBackWithATimeAlreadyPastIsClaimedBeforeWorkOfItsPriorityThatWaitedLonger() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await (await AddressAsync()).Open(Now).RunAsync(token);
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("jobs", Worker, Minute, Number, Number);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 3)).RunAsync(token);
        Clock.Advance(TimeSpan.FromSeconds(1));
        _ = await store.Run(Work.Enqueue("jobs", "one", 2, Number, 3)).RunAsync(token);
        Lease<int, int> first = Assert.Single(await store.Run(claim).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(30));
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(first.Finish(WorkOutcome.Retry(-Minute))).RunAsync(token)).Outcome);
        Assert.Equal((first.Id, 1), Assert.Single((await store.Run(claim).RunAsync(token)).Map(static lease => (lease.Id, lease.Data))));
    }

    [Fact]
    public async Task RetentionCannotReleaseADeduplicationKeyBeforeItsWindowCloses() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Operation<WriteOutcome<Guid>> enqueue = Work.Enqueue("pay", "one", 1, Number, 1, dedupe: new Dedupe("invoice", Minute));
        WriteOutcome<Guid> first = await store.Run(enqueue).RunAsync(token);
        Lease<int, int> lease = Assert.Single(await store.Run(Work.Lease("pay", Worker, Minute, Number, Number)).RunAsync(token));
        _ = await store.Run(lease.Finish(WorkOutcome.Complete)).RunAsync(token);
        Retention retention = new(FinishedWork: NodaTime.Duration.FromSeconds(1));
        Clock.Advance(TimeSpan.FromSeconds(59));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Equal(new WriteOutcome<Guid>.Deduplicated(first.Value), await store.Run(enqueue).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Inspect, retention)).RunAsync(token);
        Assert.Equal(WorkStatus.Completed, Assert.Single(await store.Run(Work.Inspect("pay", Number, Number)).RunAsync(token)).Status);
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, retention)).RunAsync(token);
        Assert.Empty(await store.Run(Work.Inspect("pay", Number, Number)).RunAsync(token));
        Assert.NotEqual(first.Value, (await store.Run(enqueue).RunAsync(token)).Value);
    }

    [Fact]
    public async Task AtTheExpiryBoundaryOnlyTheReplacementWorkerCanAdvanceTheLastCheckpoint() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        Lease<int, int> stale;
        await using (Store owner = await address.Open(Now).RunAsync(token)) {
            _ = await owner.Run(Work.Enqueue("jobs", "one", 42, Number, 3)).RunAsync(token);
            stale = Assert.Single(await owner.Run(Work.Lease("jobs", Worker, Minute, Number, Number)).RunAsync(token));
            Assert.Equal(LeaseOutcome.Applied, (await owner.Run(stale.Checkpoint(7)).RunAsync(token)).Outcome);
        }

        await using Store recovered = await address.Open(Now).RunAsync(token);
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("jobs", Worker with { ProcessId = 2 }, Minute, Number, Number);
        Clock.Advance(TimeSpan.FromMinutes(1) - TimeSpan.FromMicroseconds(1));
        Assert.Empty(await recovered.Run(claim).RunAsync(token));
        Clock.Advance(TimeSpan.FromMicroseconds(1));
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(stale.Renew(Minute)).RunAsync(token)).Outcome);
        Lease<int, int> fresh = Assert.Single(await recovered.Run(claim).RunAsync(token));
        Assert.Equal((stale.Id, 2, Some(7)), (fresh.Id, fresh.Attempt, fresh.Resume));
        Assert.True(fresh.Token.Fence > stale.Token.Fence);
        Lease<int, int> wrongToken = fresh with { Token = fresh.Token with { Token = stale.Token.Token } };
        Lease<int, int> wrongFence = fresh with { Token = fresh.Token with { Fence = stale.Token.Fence } };
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(wrongToken.Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(wrongFence.Checkpoint(11)).RunAsync(token)).Outcome);
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(stale.Checkpoint(9)).RunAsync(token)).Outcome);
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(stale.Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
        Assert.Equal(LeaseOutcome.Applied, (await recovered.Run(fresh.Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
        Assert.Equal(Some(7), Assert.Single(await recovered.Run(Work.Inspect("jobs", Number, Number)).RunAsync(token)).Checkpoint);
    }

    [Fact]
    public async Task AHeartbeatMovesTheReclaimBoundaryAndAFencedWorkerCannotFinish() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 2)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("jobs", Worker, Minute, Number, Number);
        Lease<int, int> lease = Assert.Single(await store.Run(claim).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(45));
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(lease.Renew(Minute)).RunAsync(token)).Outcome);
        Clock.Advance(TimeSpan.FromSeconds(15));
        Assert.Empty(await store.Run(claim).RunAsync(token));

        NodaTime.Duration silence = NodaTime.Duration.FromSeconds(16);
        Operation<bool> reclaim = Work.Release("jobs", lease.Id, new ReleaseAction.Reclaim(silence));
        Operation<Seq<WorkItem<int, int>>> stale = Work.Inspect("jobs", Number, Number, new WorkFilter(Status: [WorkStatus.Leased], StaleAfter: silence));
        Assert.Empty(await store.Run(stale).RunAsync(token));
        Assert.False(await store.Run(reclaim).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        Assert.Equal(lease.Id, Assert.Single(await store.Run(stale).RunAsync(token)).Id);
        Assert.True(await store.Run(reclaim).RunAsync(token));
        Assert.Equal(LeaseOutcome.Lost, (await store.Run(lease.Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
        Assert.Equal(2, Assert.Single(await store.Run(claim).RunAsync(token)).Attempt);
    }

    [Fact]
    public async Task RequeueRestartsTheAttemptBudgetWithoutDiscardingTheCheckpointOrBypassingDelay() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 1)).RunAsync(token);
        Operation<Seq<Lease<int, int>>> take = Work.Lease("jobs", Worker, Minute, Number, Number);
        Lease<int, int> lease = Assert.Single(await store.Run(take).RunAsync(token));
        Operation<bool> requeue = Work.Release("jobs", lease.Id, new ReleaseAction.Requeue(Minute));
        Assert.False(await store.Run(requeue).RunAsync(token));
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(lease.Checkpoint(17)).RunAsync(token)).Outcome);
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(lease.Finish(WorkOutcome.DeadLetter("offline"))).RunAsync(token)).Outcome);
        Assert.True(await store.Run(requeue).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(59));
        Assert.Empty(await store.Run(take).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        Lease<int, int> resumed = Assert.Single(await store.Run(take).RunAsync(token));
        Assert.Equal((lease.Id, 1, Some(17)), (resumed.Id, resumed.Attempt, resumed.Resume));
        Assert.Equal(LeaseOutcome.Lost, (await store.Run(lease.Finish(WorkOutcome.Complete)).RunAsync(token)).Outcome);
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(resumed.Finish(WorkOutcome.Cancel)).RunAsync(token)).Outcome);
        Assert.Equal(WorkStatus.Cancelled, Assert.Single(await store.Run(Work.Inspect("jobs", Number, Number)).RunAsync(token)).Status);
    }

    [Fact]
    public async Task StatusChangesBehindACursorCannotHideTheNextReadyJob() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Operation<WriteOutcome<Guid>> enqueue = Work.Enqueue("jobs", "one", 4, Number, 1);
        Guid first = (await store.Run(enqueue).RunAsync(token)).Value;
        Clock.Advance(TimeSpan.FromSeconds(1));
        Guid second = (await store.Run(enqueue).RunAsync(token)).Value;
        WorkFilter page = new(Status: [WorkStatus.Ready], Limit: 1);
        WorkItem<int, int> cursor = Assert.Single(await store.Run(Work.Inspect("jobs", Number, Number, page)).RunAsync(token));
        Assert.Equal(first, cursor.Id);
        Assert.True(await store.Run(Work.Release("jobs", first, new ReleaseAction.Cancel())).RunAsync(token));
        Clock.Advance(TimeSpan.FromSeconds(1));
        Guid third = (await store.Run(enqueue).RunAsync(token)).Value;
        Assert.Equal(second, Assert.Single(await store.Run(Work.Inspect("jobs", Number, Number, page with { After = first })).RunAsync(token)).Id);
        Assert.Equal(third, Assert.Single(await store.Run(Work.Inspect("jobs", Number, Number, page with { After = second })).RunAsync(token)).Id);
    }
}

public abstract class LocalQueueTests : QueueTests {
    [Fact]
    public async Task AFailedDecodeInsideATransactionCannotSpendTheOnlyDeliveryAttempt() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        WriteOutcome<Guid> submitted = await store.Run(Work.Enqueue("jobs", "one", 42, Number, 1)).RunAsync(token);
        StoreCodec<int> wrong = StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
        Operation<Seq<Lease<int, int>>> attempt = Work.Lease("jobs", Worker, Minute, wrong, Number).In(new Scope.WriteTransaction());
        _ = await Expect.FailReasonAsync(store.Run(attempt), StorageReason.Unreadable);

        Lease<int, int> delivery = Assert.Single(await store.Run(Work.Lease("jobs", Worker, Minute, Number, Number)).RunAsync(token));
        Assert.Equal((submitted.Value, 1), (delivery.Id, delivery.Attempt));
    }
}
