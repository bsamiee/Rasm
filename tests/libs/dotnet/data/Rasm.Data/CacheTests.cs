using System.Text.Json.Serialization.Metadata;
using CsCheck;
using NodaTime;
using Rasm.Data.Server.Caching;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests;

public abstract class CacheTests {
    protected abstract StoreAddress Address { get; }

    [Fact]
    public async Task TagEvictionIsOrdinalAndCannotCrossARegionBoundary() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        StoreCodec<int> codec = StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
        Op<int> Entry(string region, string key, string tag, int generation)
            => Cache.GetOrAdd(region, key, () => IO.pure(generation), codec, new CacheEntryPolicy(Tags: [tag]));
        Op<Seq<int>> Load(int generation) => Seq(Entry("mine", "a", "open", generation), Entry("mine", "b", "Open", generation), Entry("other", "a", "open", generation))
            .Traverse(static op => op).As();

        _ = await store.Run(Load(1)).RunAsync(token);
        _ = await store.Run(Cache.EvictTag("mine", "open")).RunAsync(token);
        Assert.Equal(Seq(2, 1, 1), await store.Run(Load(2)).RunAsync(token));
    }

    [Fact]
    public async Task AFailedFillDoesNotPoisonTheNextRequest() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        StoreCodec<int> codec = StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
        _ = await Expect.FailReasonAsync(store.Run(Cache.GetOrAdd("count", "k", static () => IO.fail<int>(Fault.Of(DataReason.Unavailable, 1)), codec)), DataReason.Unavailable);
        Assert.Equal(2, await store.Run(Cache.GetOrAdd("count", "k", static () => IO.pure(2), codec)).RunAsync(token));
    }

    public static TheoryData<CacheEntryPolicy> InvalidPolicies => new() {
        new CacheEntryPolicy(Duration: NodaTime.Duration.Zero),
        new CacheEntryPolicy(SoftTimeout: NodaTime.Duration.FromTicks(-1)),
        new CacheEntryPolicy(HardTimeout: NodaTime.Duration.Zero),
        new CacheEntryPolicy(FailSafeMax: NodaTime.Duration.Zero),
        new CacheEntryPolicy(Jitter: NodaTime.Duration.Zero),
        new CacheEntryPolicy(EagerRefresh: 0f),
        new CacheEntryPolicy(EagerRefresh: 1f),
        new CacheEntryPolicy(EagerRefresh: float.NaN),
    };

    [Theory]
    [MemberData(nameof(InvalidPolicies), DisableDiscoveryEnumeration = true)]
    public async Task InvalidTimingIsRejectedBeforeAnyFillCanStart(CacheEntryPolicy policy) {
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(TestContext.Current.CancellationToken);
        StoreCodec<int> codec = StoreCodec.Json<int>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
        _ = Expect.FailedReason(store.Check(Cache.GetOrAdd("count", "k", static () => IO.pure(1), codec, policy)), DataReason.Invalid);
    }
}

public sealed class TieredCacheTests : CacheTests {
    protected override StoreAddress Address => new TieredCacheAddress(Guid.NewGuid().ToString("N"));
}

public sealed class MemoryCacheTests : CacheTests {
    protected override StoreAddress Address => new MemoryAddress(32);

    [Fact(Timeout = 15000)]
    public async Task CancellingTheFirstWaiterCannotCancelOrDuplicateTheSharedFill() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource first = CancellationTokenSource.CreateLinkedTokenSource(token);
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<int> release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Op<int> load = Cache.GetOrAdd("mesh", 1, () => IO.liftAsync(env => {
            entered.SetResult();
            return release.Task.WaitAsync(env.Token);
        }));
        Task<int> cancelled = store.Run(load).RunAsync(first.Token).AsTask();
        await entered.Task.WaitAsync(token);
        Task<int> survivor = store.Run(load).RunAsync(token).AsTask();
        await first.CancelAsync();
        try {
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => cancelled.WaitAsync(token));
        } finally {
            release.SetResult(7);
        }
        Assert.Equal(7, await survivor);
    }

    [Fact]
    public Task RetainingASetInvalidatesExactlyItsComplementAcrossBothKindsOfLifetime()
        => Gen.Select(Gen.Bool.Array[12], Gen.Bool.Array[12]).SampleAsync(async (keep, expiring) => {
            CancellationToken token = TestContext.Current.CancellationToken;
            await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
            Op<Seq<int>> Load(int generation) => toSeq(Enumerable.Range(0, keep.Length))
                .Traverse(key => Cache.GetOrAdd("tiles", key, () => IO.pure(generation),
                    expiring[key] ? Some(new CacheEntryPolicy(Duration: NodaTime.Duration.FromDays(1))) : None)).As();

            _ = await store.Run(Load(1)).RunAsync(token);
            _ = await store.Run(Cache.Retain<int>("tiles", key => keep[key])).RunAsync(token);
            Assert.Equal(keep.Select(static held => held ? 1 : 2), await store.Run(Load(2)).RunAsync(token));
        });

    [Fact]
    public async Task ExpiringAndPermanentEntriesShareOneCapacityBudget() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(16, RegionCapacities: Map(("tiles", 4))).Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        Op<Seq<bool>> Load(bool fresh) => toSeq(Enumerable.Range(0, 8)).Traverse(key => Cache.GetOrAdd("tiles", key, () => IO.pure(fresh),
            key % 2 == 0 ? Some(new CacheEntryPolicy(Duration: NodaTime.Duration.FromDays(1))) : None)).As();
        _ = await store.Run(Load(false)).RunAsync(token);
        Assert.InRange((await store.Run(Load(true)).RunAsync(token)).Count(static fresh => fresh), 4, 8);
    }

    [Fact]
    public async Task AnOldFillFailingAfterEvictionCannotRemoveTheReplacement() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<int> release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<int> pending = store.Run(Cache.GetOrAdd("tiles", 1, () => IO.liftAsync(env => {
            entered.SetResult();
            return release.Task.WaitAsync(env.Token);
        }))).RunAsync(token).AsTask();
        await entered.Task.WaitAsync(token);
        _ = await store.Run(Cache.Evict("tiles", 1)).RunAsync(token);
        _ = await store.Run(Cache.GetOrAdd("tiles", 1, static () => IO.pure(2))).RunAsync(token);
        release.SetException(Fault.Of(DataReason.Unavailable, 1).ToErrorException());
        _ = await Expect.FailReasonAsync(IO.liftAsync(() => pending), DataReason.Unavailable);
        Assert.Equal(2, await store.Run(Cache.GetOrAdd("tiles", 1, static () => IO.pure(3))).RunAsync(token));
    }

    [Fact]
    public async Task LocalRegionsCannotPretendToHonorFailSafe() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        _ = Expect.FailedReason(store.Check(Cache.GetOrAdd("tiles", 1, static () => IO.pure(1), new CacheEntryPolicy(FailSafeMax: NodaTime.Duration.FromMinutes(1)))), DataReason.Unsupported);
    }

    [Fact]
    public async Task EvictingWithADifferentKeyTypeCannotSilentlySucceed() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        _ = await store.Run(Cache.GetOrAdd("tiles", 1, static () => IO.pure(1))).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Cache.Evict("tiles", "1")), DataReason.Invalid);
    }
}
