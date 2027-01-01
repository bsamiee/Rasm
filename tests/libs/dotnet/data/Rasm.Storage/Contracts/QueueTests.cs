using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Contracts;

// --- [TESTS] ---------------------------------------------------------------------------

public abstract class QueueTests(Func<IO<Instant>, ValueTask<StoreAddress>> provision) : StoreTests(provision) {
    private static readonly Operation<Seq<WorkItem<int, int>>> s_jobs = Work.Inspect("jobs", Number, Number);

    protected static NodaTime.Duration Minute { get; } = NodaTime.Duration.FromMinutes(1);
    protected static WorkerId Worker { get; } = new("worker", 1, Instant.FromUnixTimeSeconds(1));
    protected static Operation<Seq<Lease<int, int>>> Claim { get; } = Work.Lease("jobs", Worker, Minute, Number, Number);

    protected FakeTimeProvider Clock { get; } = new();

    protected override IO<Instant> Now => IO.lift(Clock.GetCurrentInstant);

    // --- [DEDUPLICATION]

    [Fact]
    public async Task CompetingSubmissionsCannotReplaceTheWinningPayloadOrResetItsAttemptBudget() {
        StoreAddress address = await AddressAsync();
        await using Store one = await address.Open(Now).RunTestAsync();
        await using Store two = await address.Open(Now).RunTestAsync();
        static async Task<(int Amount, WriteOutcome<Guid> Job)> SubmitAsync(Store store, int amount)
            => (amount, await store.Run(Work.Enqueue("jobs", "one", amount, Number, amount, dedupe: new Dedupe("invoice"))).RunTestAsync());

        (int Amount, WriteOutcome<Guid> Job)[] results = await Fixtures.TogetherAsync(() => SubmitAsync(one, 2), () => SubmitAsync(two, 7));
        (int winningAmount, WriteOutcome<Guid> winner) = Assert.Single(results, static result => !result.Job.Deduplicated);
        Assert.Equal(winner.Value, Assert.Single(results, static result => result.Job.Deduplicated).Job.Value);
        await using Store reader = await address.Open(Now).RunTestAsync();
        WorkItem<int, int> item = Assert.Single(await reader.Run(s_jobs).RunTestAsync());
        Assert.Equal((winner.Value, winningAmount, winningAmount), (item.Id, item.Data, item.MaxAttempts));
    }

    [Fact]
    public async Task ADedupeKeyIsReservedOnlyInsideItsOwnPartition() {
        await using Store store = await OpenAsync();
        Dedupe key = new("invoice");
        Guid west = (await store.Run(Work.Enqueue("jobs", "west", 17, Number, 1, dedupe: key)).RunTestAsync()).Value;
        WriteOutcome<Guid> east = await store.Run(Work.Enqueue("jobs", "east", 4, Number, 1, dedupe: key)).RunTestAsync();
        Assert.False(east.Deduplicated);
        Assert.NotEqual(west, east.Value);
        Seq<Lease<int, int>> claims = await store.Run(Work.Lease("jobs", Worker, Minute, Number, Number, 2)).RunTestAsync();
        Assert.Equal([("east", 4), ("west", 17)], claims.Select(static job => (job.Partition, job.Data)).OrderBy(static row => row.Partition, StringComparer.Ordinal));
    }

    [Fact]
    public async Task RetentionCannotReleaseADeduplicationKeyBeforeItsWindowCloses() {
        await using Store store = await OpenAsync();
        Operation<WriteOutcome<Guid>> enqueue = Work.Enqueue("pay", "one", 1, Number, 1, dedupe: new Dedupe("invoice", Minute));
        WriteOutcome<Guid> first = await store.Run(enqueue).RunTestAsync();
        Lease<int, int> lease = Assert.Single(await store.Run(Work.Lease("pay", Worker, Minute, Number, Number)).RunTestAsync());
        _ = await store.Run(lease.Finish(WorkOutcome.Complete)).RunTestAsync();
        Maintenance maintenance = new(FinishedWork: NodaTime.Duration.FromSeconds(1));
        Clock.Advance(TimeSpan.FromSeconds(59));
        _ = await store.Run(maintenance.Run()).RunTestAsync();
        Assert.Equal(new WriteOutcome<Guid>(first.Value, Deduplicated: true), await store.Run(enqueue).RunTestAsync());
        Clock.Advance(TimeSpan.FromSeconds(1));
        _ = await store.Run(maintenance.Run(inspect: true)).RunTestAsync();
        Assert.Equal(WorkStatus.Completed, Assert.Single(await store.Run(Work.Inspect("pay", Number, Number)).RunTestAsync()).Status);
        _ = await store.Run(maintenance.Run()).RunTestAsync();
        Assert.Empty(await store.Run(Work.Inspect("pay", Number, Number)).RunTestAsync());
        Assert.NotEqual(first.Value, (await store.Run(enqueue).RunTestAsync()).Value);
    }

    // --- [SCHEDULING]

    [Fact]
    public async Task DelaysAndPartitionsFilterBeforePriorityAndAnExhaustedRetryKeepsItsReason() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Work.Enqueue("q", "b", 10, Number, 1, priority: 10)).RunTestAsync();
        _ = await store.Run(Work.Enqueue("q", "a", 9, Number, 1, priority: 9, delay: Minute)).RunTestAsync();
        _ = await store.Run(Work.Enqueue("q", "a", 1, Number, 1, priority: 1)).RunTestAsync();
        _ = await store.Run(Work.Enqueue("q", "a", 3, Number, 2, priority: 3)).RunTestAsync();
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("q", Worker, Minute, Number, Number, partition: "a");
        Lease<int, int> first = Assert.Single(await store.Run(claim).RunTestAsync());
        Assert.Equal(3, first.Data);
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(first.Finish(WorkOutcome.Retry(Minute, "busy"))).RunTestAsync()).Outcome);
        WorkItem<int, int> waiting = Assert.Single(await store.Run(Work.Inspect("q", Number, Number, new WorkFilter(Id: first.Id))).RunTestAsync());
        Assert.Equal((WorkStatus.Ready, 3, Clock.GetUtcNow().AddMinutes(1).ToInstant(), Some("busy")), (waiting.Status, waiting.Priority, waiting.VisibleAt, waiting.Detail));
        Assert.Equal(1, Assert.Single(await store.Run(claim).RunTestAsync()).Data);
        Clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Equal(9, Assert.Single(await store.Run(claim).RunTestAsync()).Data);
        Lease<int, int> retry = Assert.Single(await store.Run(claim).RunTestAsync());
        Assert.Equal(first.Id, retry.Id);
        _ = await store.Run(retry.Finish(WorkOutcome.Retry(NodaTime.Duration.Zero, "full"))).RunTestAsync();
        WorkItem<int, int> item = Assert.Single(await store.Run(Work.Inspect("q", Number, Number, new WorkFilter(Id: first.Id))).RunTestAsync());
        Assert.Equal((WorkStatus.DeadLettered, 2, Some("full")), (item.Status, item.Attempts, item.Detail));
    }

    [Fact]
    public async Task APriorityGivenWhileWaitingDecidesTheNextClaimAndLeavesFinishedWorkAlone() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 2, priority: 1)).RunTestAsync();
        Guid urgent = (await store.Run(Work.Enqueue("jobs", "one", 2, Number, 2)).RunTestAsync()).Value;
        Operation<bool> front = Work.Release("jobs", urgent, new ReleaseAction.Prioritize(2));
        Assert.True(await store.Run(front).RunTestAsync());
        Lease<int, int> first = Assert.Single(await store.Run(Claim).RunTestAsync());
        Assert.Equal((urgent, 2), (first.Id, first.Data));
        Assert.True(await store.Run(front).RunTestAsync());
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(first.Finish(WorkOutcome.Complete)).RunTestAsync()).Outcome);
        Assert.False(await store.Run(front).RunTestAsync());
        Assert.Equal(1, Assert.Single(await store.Run(Claim).RunTestAsync()).Data);
    }

    [Fact]
    public async Task WorkGivenBackWithATimeAlreadyPastIsClaimedBeforeWorkOfItsPriorityThatWaitedLonger() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 3)).RunTestAsync();
        Clock.Advance(TimeSpan.FromSeconds(1));
        _ = await store.Run(Work.Enqueue("jobs", "one", 2, Number, 3)).RunTestAsync();
        Lease<int, int> first = Assert.Single(await store.Run(Claim).RunTestAsync());
        Clock.Advance(TimeSpan.FromSeconds(30));
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(first.Finish(WorkOutcome.Retry(-Minute))).RunTestAsync()).Outcome);
        Assert.Equal((first.Id, 1), Assert.Single((await store.Run(Claim).RunTestAsync()).Map(static lease => (lease.Id, lease.Data))));
    }

    // --- [LEASES]

    [Fact]
    public async Task TwoWorkersCannotBothClaimTheLastJob() {
        StoreAddress address = await AddressAsync();
        await using Store one = await address.Open(Now).RunTestAsync();
        await using Store two = await address.Open(Now).RunTestAsync();
        Guid job = (await one.Run(Work.Enqueue("jobs", "one", 3, Number, 2)).RunTestAsync()).Value;
        static async Task<(WorkerId Worker, Seq<Lease<int, int>> Claims)> ClaimAsync(Store store, WorkerId worker)
            => (worker, await store.Run(Work.Lease("jobs", worker, Minute, Number, Number)).RunTestAsync());

        (WorkerId Worker, Seq<Lease<int, int>> Claims)[] results = await Fixtures.TogetherAsync(
            () => ClaimAsync(one, Worker), () => ClaimAsync(two, Worker with { ProcessId = 2 }));
        (WorkerId owner, Seq<Lease<int, int>> claims) = Assert.Single(results, static result => !result.Claims.IsEmpty);
        Assert.Equal(job, Assert.Single(claims).Id);
        WorkItem<int, int> held = Assert.Single(await two.Run(s_jobs).RunTestAsync());
        Assert.Equal((job, Some(owner), 1), (held.Id, held.Owner, held.Attempts));
    }

    [Fact]
    public async Task AtTheExpiryBoundaryOnlyTheReplacementWorkerCanAdvanceTheLastCheckpoint() {
        StoreAddress address = await AddressAsync();
        Lease<int, int> stale;
        await using (Store owner = await address.Open(Now).RunTestAsync()) {
            _ = await owner.Run(Work.Enqueue("jobs", "one", 42, Number, 3)).RunTestAsync();
            stale = Assert.Single(await owner.Run(Claim).RunTestAsync());
            Assert.Equal(LeaseOutcome.Applied, (await owner.Run(stale.Checkpoint(7)).RunTestAsync()).Outcome);
        }

        await using Store recovered = await address.Open(Now).RunTestAsync();
        Operation<Seq<Lease<int, int>>> claim = Work.Lease("jobs", Worker with { ProcessId = 2 }, Minute, Number, Number);
        Clock.Advance(TimeSpan.FromMinutes(1) - TimeSpan.FromMicroseconds(1));
        Assert.Empty(await recovered.Run(claim).RunTestAsync());
        Clock.Advance(TimeSpan.FromMicroseconds(1));
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(stale.Renew(Minute)).RunTestAsync()).Outcome);
        Lease<int, int> fresh = Assert.Single(await recovered.Run(claim).RunTestAsync());
        Assert.Equal((stale.Id, 2, Some(7)), (fresh.Id, fresh.Attempt, fresh.Resume));
        Assert.True(fresh.Token.Fence > stale.Token.Fence);
        Lease<int, int> wrongToken = fresh with { Token = fresh.Token with { Token = stale.Token.Token } };
        Lease<int, int> wrongFence = fresh with { Token = fresh.Token with { Fence = stale.Token.Fence } };
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(wrongToken.Finish(WorkOutcome.Complete)).RunTestAsync()).Outcome);
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(wrongFence.Checkpoint(11)).RunTestAsync()).Outcome);
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(stale.Checkpoint(9)).RunTestAsync()).Outcome);
        Assert.Equal(LeaseOutcome.Lost, (await recovered.Run(stale.Finish(WorkOutcome.Complete)).RunTestAsync()).Outcome);
        Assert.Equal(LeaseOutcome.Applied, (await recovered.Run(fresh.Finish(WorkOutcome.Complete)).RunTestAsync()).Outcome);
        Assert.Equal(Some(7), Assert.Single(await recovered.Run(s_jobs).RunTestAsync()).Checkpoint);
    }

    [Fact]
    public async Task AHeartbeatMovesTheReclaimBoundaryAndAFencedWorkerCannotFinish() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 2)).RunTestAsync();
        Lease<int, int> lease = Assert.Single(await store.Run(Claim).RunTestAsync());
        Clock.Advance(TimeSpan.FromSeconds(45));
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(lease.Renew(Minute)).RunTestAsync()).Outcome);
        Clock.Advance(TimeSpan.FromSeconds(15));
        Assert.Empty(await store.Run(Claim).RunTestAsync());

        NodaTime.Duration silence = NodaTime.Duration.FromSeconds(16);
        Operation<bool> reclaim = Work.Release("jobs", lease.Id, new ReleaseAction.Reclaim(silence));
        Operation<Seq<WorkItem<int, int>>> stale = Work.Inspect("jobs", Number, Number, new WorkFilter(Status: [WorkStatus.Leased], StaleAfter: silence));
        Assert.Empty(await store.Run(stale).RunTestAsync());
        Assert.False(await store.Run(reclaim).RunTestAsync());
        Clock.Advance(TimeSpan.FromSeconds(1));
        Assert.Equal(lease.Id, Assert.Single(await store.Run(stale).RunTestAsync()).Id);
        Assert.True(await store.Run(reclaim).RunTestAsync());
        Assert.Equal(LeaseOutcome.Lost, (await store.Run(lease.Finish(WorkOutcome.Complete)).RunTestAsync()).Outcome);
        Assert.Equal(2, Assert.Single(await store.Run(Claim).RunTestAsync()).Attempt);
    }

    // --- [LIFECYCLE]

    [Fact]
    public async Task CancellationWinsAgainstCompletionAndAnExpiredCancelledLeaseNeverReappears() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 3)).RunTestAsync();
        _ = await store.Run(Work.Enqueue("jobs", "two", 2, Number, 3)).RunTestAsync();
        Operation<Seq<Lease<int, int>>> take = Work.Lease("jobs", Worker, Minute, Number, Number, 2);
        Seq<Lease<int, int>> leases = await store.Run(take).RunTestAsync();
        Assert.True(await store.Run(Work.Release("jobs", leases[0].Id, new ReleaseAction.Cancel())).RunTestAsync());
        Assert.True(await store.Run(Work.Release("jobs", leases[1].Id, new ReleaseAction.Cancel())).RunTestAsync());
        Assert.Equal(LeaseOutcome.Cancelled, (await store.Run(leases[0].Finish(WorkOutcome.Complete)).RunTestAsync()).Outcome);
        Clock.Advance(TimeSpan.FromMinutes(1));
        Assert.Empty(await store.Run(take).RunTestAsync());
        Assert.Equal(Seq(WorkStatus.Cancelled, WorkStatus.Cancelled), (await store.Run(s_jobs).RunTestAsync()).Map(static row => row.Status));
    }

    [Fact]
    public async Task RequeueRestartsTheAttemptBudgetWithoutDiscardingTheCheckpointOrBypassingDelay() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Work.Enqueue("jobs", "one", 1, Number, 1)).RunTestAsync();
        Lease<int, int> lease = Assert.Single(await store.Run(Claim).RunTestAsync());
        Operation<bool> requeue = Work.Release("jobs", lease.Id, new ReleaseAction.Requeue(Minute));
        Assert.False(await store.Run(requeue).RunTestAsync());
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(lease.Checkpoint(17)).RunTestAsync()).Outcome);
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(lease.Finish(WorkOutcome.DeadLetter("offline"))).RunTestAsync()).Outcome);
        Assert.True(await store.Run(requeue).RunTestAsync());
        Clock.Advance(TimeSpan.FromSeconds(59));
        Assert.Empty(await store.Run(Claim).RunTestAsync());
        Clock.Advance(TimeSpan.FromSeconds(1));
        Lease<int, int> resumed = Assert.Single(await store.Run(Claim).RunTestAsync());
        Assert.Equal((lease.Id, 1, Some(17)), (resumed.Id, resumed.Attempt, resumed.Resume));
        Assert.Equal(LeaseOutcome.Lost, (await store.Run(lease.Finish(WorkOutcome.Complete)).RunTestAsync()).Outcome);
        Assert.Equal(LeaseOutcome.Applied, (await store.Run(resumed.Finish(WorkOutcome.Cancel)).RunTestAsync()).Outcome);
        Assert.Equal(WorkStatus.Cancelled, Assert.Single(await store.Run(s_jobs).RunTestAsync()).Status);
    }

    [Fact]
    public async Task StatusChangesBehindACursorCannotHideTheNextReadyJob() {
        await using Store store = await OpenAsync();
        Operation<WriteOutcome<Guid>> enqueue = Work.Enqueue("jobs", "one", 4, Number, 1);
        Guid first = (await store.Run(enqueue).RunTestAsync()).Value;
        Clock.Advance(TimeSpan.FromSeconds(1));
        Guid second = (await store.Run(enqueue).RunTestAsync()).Value;
        WorkFilter page = new(Status: [WorkStatus.Ready], Limit: 1);
        WorkItem<int, int> cursor = Assert.Single(await store.Run(Work.Inspect("jobs", Number, Number, page)).RunTestAsync());
        Assert.Equal(first, cursor.Id);
        Assert.True(await store.Run(Work.Release("jobs", first, new ReleaseAction.Cancel())).RunTestAsync());
        Clock.Advance(TimeSpan.FromSeconds(1));
        Guid third = (await store.Run(enqueue).RunTestAsync()).Value;
        Assert.Equal(second, Assert.Single(await store.Run(Work.Inspect("jobs", Number, Number, page with { After = first })).RunTestAsync()).Id);
        Assert.Equal(third, Assert.Single(await store.Run(Work.Inspect("jobs", Number, Number, page with { After = second })).RunTestAsync()).Id);
    }
}

public abstract class LocalQueueTests(Func<IO<Instant>, ValueTask<StoreAddress>> provision) : QueueTests(provision) {
    [Fact]
    public async Task AFailedDecodeInsideATransactionCannotSpendTheOnlyDeliveryAttempt() {
        await using Store store = await OpenAsync();
        WriteOutcome<Guid> submitted = await store.Run(Work.Enqueue("jobs", "one", 42, Number, 1)).RunTestAsync();
        StoreCodec<int> wrong = StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
        Operation<Seq<Lease<int, int>>> attempt = Work.Lease("jobs", Worker, Minute, wrong, Number).In(new Scope.WriteTransaction());
        _ = await Expect.FailReasonAsync(store.Run(attempt), StorageReason.Unreadable);

        Lease<int, int> delivery = Assert.Single(await store.Run(Claim).RunTestAsync());
        Assert.Equal((submitted.Value, 1), (delivery.Id, delivery.Attempt));
    }
}
