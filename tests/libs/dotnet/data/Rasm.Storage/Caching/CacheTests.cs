using System.Text.Json.Serialization.Metadata;
using CsCheck;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Databases.TieredCache;
using Rasm.Storage.Caching;
using Rasm.Storage.Serialization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Caching;

// --- [TESTS] ---------------------------------------------------------------------------

public abstract class CacheTests {
    protected static StoreCodec<int> Json { get; } = StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
    protected static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));

    protected abstract StoreAddress Address { get; }

    [Fact]
    public async Task TagEvictionIsOrdinalAndCannotCrossARegionBoundary() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(Now).RunAsync(token);
        Operation<int> Entry(string region, string key, string tag, int generation) => Cache.Entry(region, key, Json).GetOrAdd(() => IO.pure(generation), new CacheEntryPolicy(Tags: [tag]));
        Operation<Seq<int>> Load(int generation)
            => Seq(Entry("mine", "a", "open", generation), Entry("mine", "b", "Open", generation), Entry("other", "a", "open", generation))
                .Traverse(static op => op).As();

        _ = await store.Run(Load(1)).RunAsync(token);
        _ = await store.Run(Cache.EvictTags("mine", "open")).RunAsync(token);
        Assert.Equal(Seq(2, 1, 1), await store.Run(Load(2)).RunAsync(token));
    }

    [Fact]
    public async Task KeyEvictionLeavesTheSameKeyInOtherRegionsAndItsNeighborsIntact() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(Now).RunAsync(token);
        Operation<Seq<int>> Read(int generation)
            => Seq(("a", "x"), ("a", "y"), ("b", "x")).Traverse(
                pair => Cache.Entry(pair.Item1, pair.Item2, Json).GetOrAdd(() => IO.pure(generation))).As();
        _ = await store.Run(Read(1)).RunAsync(token);
        _ = await store.Run(Cache.Remove("a", "x")).RunAsync(token);
        Assert.Equal(Seq(2, 1, 1), await store.Run(Read(2)).RunAsync(token));
    }

    [Fact]
    public async Task AFailedFillDoesNotPoisonTheNextRequest() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(Now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Cache.Entry("count", "k", Json).GetOrAdd(static () => IO.fail<int>(Fault.Of(StorageReason.Unavailable, 1)))), StorageReason.Unavailable);
        Assert.Equal(2, await store.Run(Cache.Entry("count", "k", Json).GetOrAdd(static () => IO.pure(2))).RunAsync(token));
    }

    public static TheoryData<CacheEntryPolicy> InvalidPolicies
        => [
            new CacheEntryPolicy(Expiry: NodaTime.Duration.Zero),
            new CacheEntryPolicy(SoftTimeout: NodaTime.Duration.FromTicks(-1)),
            new CacheEntryPolicy(HardTimeout: NodaTime.Duration.Zero),
            new CacheEntryPolicy(FailSafeMax: NodaTime.Duration.Zero),
            new CacheEntryPolicy(Jitter: NodaTime.Duration.Zero),
            new CacheEntryPolicy(EagerRefresh: 0f),
            new CacheEntryPolicy(EagerRefresh: 1f),
            new CacheEntryPolicy(EagerRefresh: float.NaN),
        ];

    [Theory]
    [MemberData(nameof(InvalidPolicies), DisableDiscoveryEnumeration = true)]
    public async Task InvalidTimingIsRejectedBeforeAnyFillCanStart(CacheEntryPolicy policy) {
        await using Store store = await Address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(store.Run(Cache.Entry("count", "k", Json).GetOrAdd(static () => IO.pure(1), policy)), StorageReason.Invalid);
    }
}

public sealed class TieredCacheTests : CacheTests {
    protected override StoreAddress Address => new TieredCacheAddress(Guid.NewGuid().ToString("N"));
}

public sealed class MemoryCacheTests : CacheTests {
    protected override StoreAddress Address => new MemoryAddress(32);

    // --- [FILLS]

    [Fact(Timeout = 15000)]
    public async Task CancellingTheFirstWaiterAtExpiryLeavesOneSharedFillWithAFreshLifetime() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource first = CancellationTokenSource.CreateLinkedTokenSource(token);
        FakeTimeProvider clock = new();
        NodaTime.Duration lifetime = NodaTime.Duration.FromSeconds(1);
        await using Store store = await new MemoryAddress(32, DefaultExpiry: lifetime).Open(IO.lift(clock.GetCurrentInstant)).RunAsync(token);
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<int> release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Operation<int> load = Cache.Entry<int, int>("mesh", 1).GetOrAdd(() => IO.liftAsync(env => {
            entered.SetResult();
            return release.Task.WaitAsync(env.Token);
        }));
        Task<int> cancelled = store.Run(load).RunAsync(first.Token).AsTask();
        await entered.Task.WaitAsync(token);
        clock.Advance(lifetime.ToTimeSpan());
        Task<int> survivor = store.Run(load).RunAsync(token).AsTask();
        await first.CancelAsync();
        try {
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => cancelled.WaitAsync(token));
        } finally {
            release.SetResult(7);
        }

        Assert.Equal(7, await survivor);
        Operation<int> next = Cache.Entry<int, int>("mesh", 1).GetOrAdd(static () => IO.pure(8));
        Assert.Equal(7, await store.Run(next).RunAsync(token));
        clock.Advance(lifetime.ToTimeSpan());
        Assert.Equal(8, await store.Run(next).RunAsync(token));
    }

    [Fact(Timeout = 15000)]
    public async Task AnOldFillFailingAfterEvictionCannotRemoveTheReplacement() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(Now).RunAsync(token);
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Unit> release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Operation<int> old = Cache.Entry<int, int>("tiles", 1).GetOrAdd(() => IO.liftAsync(env => {
            entered.SetResult();
            return release.Task.WaitAsync(env.Token);
        }).Bind(static _ => IO.fail<int>(Fault.Of(StorageReason.Unavailable, 1))));
        Task<Fault<StorageReason>> pending = Expect.FailReasonAsync(store.Run(old), StorageReason.Unavailable);
        await entered.Task.WaitAsync(token);
        _ = await store.Run(Cache.Remove("tiles", 1)).RunAsync(token);
        _ = await store.Run(Cache.Entry<int, int>("tiles", 1).GetOrAdd(static () => IO.pure(2))).RunAsync(token);
        release.SetResult(unit);
        _ = await pending;
        Assert.Equal(2, await store.Run(Cache.Entry<int, int>("tiles", 1).GetOrAdd(static () => IO.pure(3))).RunAsync(token));
    }

    // --- [EVICTION]

    [Fact]
    public Task RetainingASetInvalidatesExactlyItsComplementAcrossBothKindsOfLifetime()
        => Gen.Bool.Array[12].Select(Gen.Bool.Array[12]).SampleAsync(async (keep, expiring) => {
            CancellationToken token = TestContext.Current.CancellationToken;
            await using Store store = await Address.Open(Now).RunAsync(token);
            Operation<Seq<int>> Load(int generation)
                => toSeq(Enumerable.Range(0, keep.Length))
                    .Traverse(key => Cache.Entry<int, int>("tiles", key).GetOrAdd(() => IO.pure(generation),
                        expiring[key] ? Some(new CacheEntryPolicy(Expiry: NodaTime.Duration.FromDays(1))) : None)).As();

            _ = await store.Run(Load(1)).RunAsync(token);
            _ = await store.Run(Cache.Retain<int>("tiles", key => keep[key])).RunAsync(token);
            Assert.Equal(keep.Select(static held => held ? 1 : 2), await store.Run(Load(2)).RunAsync(token));
        });

    [Fact]
    public async Task ExpiringAndPermanentEntriesShareOneCapacityBudget() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(16, RegionCapacities: Map(("tiles", 4))).Open(Now).RunAsync(token);
        Operation<Seq<int>> Fill(int start, int generation)
            => toSeq(Enumerable.Range(start, 4)).Traverse(key => Cache.Entry<int, int>("tiles", key).GetOrAdd(() => IO.pure(generation),
                key % 2 is 0 ? Some(new CacheEntryPolicy(Expiry: NodaTime.Duration.FromDays(1))) : None)).As();
        _ = await store.Run(Fill(0, 1)).RunAsync(token);
        Assert.Equal(Seq(1, 1, 1, 1), await store.Run(Fill(0, 2)).RunAsync(token));
        _ = await store.Run(Fill(4, 3)).RunAsync(token);
        Atom<ImmutableHashSet<int>> resident = Atom(ImmutableHashSet<int>.Empty);
        _ = await store.Run(Cache.Retain<int>("tiles", key => resident.Swap(keys => keys.Add(key)).Contains(key))).RunAsync(token);
        Assert.Equal(4, resident.Value.Count);
    }

    [Fact]
    public async Task EvictingWithADifferentKeyTypeCannotSilentlySucceed() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(Now).RunAsync(token);
        _ = await store.Run(Cache.Entry<int, int>("tiles", 1).GetOrAdd(static () => IO.pure(1))).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Cache.Remove("tiles", "1")), StorageReason.Invalid);
        Assert.Equal(1, await store.Run(Cache.Entry<int, int>("tiles", 1).GetOrAdd(static () => IO.pure(2))).RunAsync(token));
    }

    // --- [POLICIES]

    public static TheoryData<MemoryAddress> InvalidRegions
        => [
            new MemoryAddress(0),
            new MemoryAddress(8, RegionCapacities: Map(("tiles", 8), ("frames", -1))),
            new MemoryAddress(8, DefaultExpiry: NodaTime.Duration.Zero),
        ];

    [Theory]
    [MemberData(nameof(InvalidRegions), DisableDiscoveryEnumeration = true)]
    public async Task InvalidRegionalDefaultsAreRejectedBeforeAnyKeyIsRequested(MemoryAddress address) => _ = await Expect.FailReasonAsync(address.Open(Now), StorageReason.Invalid);

    public static TheoryData<CacheEntryPolicy> DistributedPolicies
        => [
            new CacheEntryPolicy(FailSafeMax: NodaTime.Duration.FromMinutes(1)),
            new CacheEntryPolicy(SoftTimeout: NodaTime.Duration.FromSeconds(1)),
            new CacheEntryPolicy(HardTimeout: NodaTime.Duration.FromSeconds(2)),
            new CacheEntryPolicy(Jitter: NodaTime.Duration.FromSeconds(3)),
            new CacheEntryPolicy(EagerRefresh: 0.5f),
        ];

    [Theory]
    [MemberData(nameof(DistributedPolicies), DisableDiscoveryEnumeration = true)]
    public async Task LocalRegionsRefuseValidTimingOptionsTheyCannotHonor(CacheEntryPolicy policy) {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(Now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Cache.Entry<int, int>("tiles", 1).GetOrAdd(static () => IO.pure(1), policy)), StorageReason.Unsupported);
    }
}
