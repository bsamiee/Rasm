using System.Globalization;
using CsCheck;
using NodaTime;
using Rasm.Databases.Valkey;
using Rasm.Storage.Caching;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Testing;
using Rasm.Testing.Containers;
using StackExchange.Redis;
using Xunit;

namespace Rasm.Databases.Tests.Valkey;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ValkeyTests(DurableValkey durable, EvictingValkey evicting) : IClassFixture<DurableValkey>, IClassFixture<EvictingValkey> {
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(0));
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();

    private ValkeyAddress Durable() => new(durable.ConnectionString, new ValkeyMode.DurableKeyValue(), $"{Guid.NewGuid():N}:");
    private ValkeyAddress Evicting() => new(evicting.ConnectionString, new ValkeyMode.Cache(), $"{Guid.NewGuid():N}:");

    // --- [DURABLE_STORE]

    [Fact]
    public async Task AConcurrentChangeToAReadKeyAbortsTheWholeTransactionWithoutReplayingTheCallback() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = Durable();
        await using Store reader = await address.Open(s_now).RunAsync(token);
        await using Store writer = await address.Open(s_now).RunAsync(token);
        _ = await reader.Run(KeyValue.Set("orders", "total", 10, s_number)).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<Revision> transaction = Operation.Transaction(inner =>
            from attempt in attempts.SwapIO(static n => n + 1)
            from prior in inner.Run(KeyValue.Get("orders", "total", s_number))
            from pending in inner.Run(KeyValue.Set("orders", "pending", prior.Map(static row => row.Value).IfNone(0), s_number))
            from changed in writer.Run(KeyValue.Set("orders", "total", 11, s_number))
            from approved in inner.Run(new DocumentSet<int>("orders", s_number).Put("approved", attempt))
            select approved);
        _ = await Expect.FailReasonAsync(reader.Run(transaction), StorageReason.Contended);
        Assert.Equal(1, attempts.Value);
        await using ConnectionMultiplexer connection = await ConnectionMultiplexer.ConnectAsync(address.Configuration);
        IDatabase database = connection.GetDatabase();
        Assert.Equal(0L, await database.Keys.ExistsAsync([
            $"{address.KeyPrefix}doc:{{orders}}:approved", $"{address.KeyPrefix}kv:{{orders}}:pending", $"{address.KeyPrefix}idx:doc:{{orders}}",
        ], cancellationToken: token));
        string[] members = await use(IO.liftVAsync(env => database.SortedSets.RangeAsync(
                $"{address.KeyPrefix}idx:kv:{{orders}}", SortedSetRange.ByRank(0, -1), cancellationToken: env.Token)))
            .Map(static lease => lease.Span.ToArray().Select(static key => key.ToString()).ToArray())
            .Bracket().RunAsync(token);
        Assert.Equal("total", Assert.Single(members));
        Assert.Equal(11, Assert.Single((await reader.Run(KeyValue.Get("orders", "total", s_number)).RunAsync(token)).ToSeq()).Value);
    }

    [Fact]
    public async Task LexicalPagesFillPastExpiredIndexMembersAndPruneThemWithoutTouchingNeighbors() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = Durable();
        await using Store store = await address.Open(s_now).RunAsync(token);
        await using ConnectionMultiplexer connection = await ConnectionMultiplexer.ConnectAsync(address.Configuration);
        IDatabase raw = connection.GetDatabase();
        await Gen.Int[17, 50].Select(Gen.Int[1, 5], Gen.OneOf("café/", "ر/", "a[*]/")).SampleAsync(async (expired, limit, prefix) => {
            string space = $"part:{{{Guid.NewGuid():N}}}";
            RedisKey index = $"{address.KeyPrefix}idx:kv:{{{Uri.EscapeDataString(space)}}}";
            string cursor = prefix + "0";
            string[] live = [cursor, .. Enumerable.Range(1, 6).Select(i => string.Create(CultureInfo.InvariantCulture, $"{prefix}b{i}")), "終"];
            await Task.WhenAll(live.Select(key => store.Run(KeyValue.Set(space, key, 1, s_number)).RunAsync(token).AsTask()));
            SortedSetEntry[] ghosts = [.. Enumerable.Range(0, expired).Select(i => new SortedSetEntry(string.Create(CultureInfo.InvariantCulture, $"{prefix}a{i}"), 0))];
            _ = await raw.SortedSets.AddAsync(index, ghosts, cancellationToken: token);
            Seq<string> page = await store.Run(KeyValue.Scan(space, new Page(prefix, cursor, limit))).RunAsync(token);
            Assert.Equal(live.Skip(1).Take(limit), page.AsEnumerable(), StringComparer.Ordinal);
            string[] members = await use(IO.liftVAsync(env => raw.SortedSets.RangeAsync(index, SortedSetRange.ByRank(0, -1), cancellationToken: env.Token)))
                .Map(static lease => lease.Span.ToArray().Select(static key => key.ToString()).ToArray())
                .Bracket().RunAsync(token);
            Assert.Equal(live.Order(StringComparer.Ordinal), members, StringComparer.Ordinal);
        }, iter: 12, threads: 1);
    }

    public static TheoryData<string, string[]> Bounds
        => new() {
            { "a", ["b", "ba", "bz"] },
            { "b", ["ba", "bz"] },
            { "bb", ["bz"] },
            { "c", [] },
        };

    [Theory]
    [MemberData(nameof(Bounds))]
    public async Task DocumentPagesIntersectTheExclusiveCursorWithThePrefixAfterAHashDisappears(string after, string[] expected) {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = Durable();
        await using Store store = await address.Open(s_now).RunAsync(token);
        Seq<string> keys = ["a", "b", "ba", "bm", "bz", "c"];
        DocumentSet<int> files = new("files", s_number);
        _ = await store.Run(Operation.Traverse(keys, key => files.Put(key, 1)).In(new Scope.Batch())).RunAsync(token);
        await using ConnectionMultiplexer connection = await ConnectionMultiplexer.ConnectAsync(address.Configuration);
        IDatabase raw = connection.GetDatabase();
        Assert.True(await raw.Keys.DeleteAsync($"{address.KeyPrefix}doc:{{files}}:bm", cancellationToken: token));
        Seq<Stored<Unit>> page = await store.Run(Document.List("files", new Page("b", after, 3))).RunAsync(token);
        Assert.Equal(expected, page.Select(static row => row.Key), StringComparer.Ordinal);
    }

    [Fact]
    public async Task AKeyAfterTheCursorInUtf8OrderIsListedEvenWhenItsUtf16FormSortsFirst() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await Durable().Open(s_now).RunAsync(token);
        string space = $"runes:{{{Guid.NewGuid():N}}}";
        _ = await store.Run(KeyValue.Set(space, "\uE000", 1, s_number)).RunAsync(token);
        _ = await store.Run(KeyValue.Set(space, "\U00010000", 2, s_number)).RunAsync(token);
        Seq<string> page = await store.Run(KeyValue.Scan(space, new Page(After: "\uE000", Limit: 1))).RunAsync(token);
        Assert.Equal(["\U00010000"], page.AsEnumerable(), StringComparer.Ordinal);
    }

    [Fact(Timeout = 30_000)]
    public async Task OnlySuccessfulBatchedWritesPublishAndNoOtherKeyPrefixLeaksThroughTheSubscription() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = Durable();
        await using Store reader = await address.Open(s_now).RunAsync(token);
        await using Store writer = await address.Open(s_now).RunAsync(token);
        await using Store neighbor = await Durable().Open(s_now).RunAsync(token);
        _ = await writer.Run(KeyValue.Set("orders", "taken", 1, s_number)).RunAsync(token);
        Source<ChangeNotice> watch = await reader.Run(ChangeNotice.Watch("orders")).RunAsync(token);
        IO<Unit> publish = IO.liftAsync(async env => {
            _ = await neighbor.Run(KeyValue.Set("orders", "unrelated", 2, s_number)).RunAsync(env.Token);
            await Expect.FailReasonAsync(writer.Run(KeyValue.Set("orders", "taken", 3, s_number, new Precondition.Absent()).In(new Scope.Batch())), StorageReason.Taken);
            _ = await writer.Run(KeyValue.Set("orders", "accepted", 4, s_number, new Precondition.Absent()).In(new Scope.Batch())).RunAsync(env.Token);
            Option<long> subscribers = await writer.Run(ChangeNotice.Publish("orders", "done").In(new Scope.Batch())).RunAsync(env.Token);
            Assert.Equal(Some(1L), subscribers);
            return unit;
        });
        Seq<string> keys = await watch.ReduceIO(Seq<string>(), (seen, notice) => notice.Kind switch {
            ChangeKind.Invalidated => publish.Map(_ => Reduced.Continue(seen)),
            ChangeKind.Channel => Reduced.DoneIO(seen),
            _ => Reduced.ContinueIO(seen.Add(notice.Key)),
        }).RunAsync(token);
        Assert.Equal(Seq("accepted"), keys);
        Assert.Equal(Some(0L), await writer.Run(ChangeNotice.Publish("orders", "after")).RunAsync(token));
    }

    // --- [CACHE]

    [Fact(Timeout = 30_000)]
    public async Task IndependentClientsShareOneFillAndTagEvictionSurvivesReopeningBothConnections() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = Evicting();
        Atom<int> calls = Atom(0);
        TaskCompletionSource<int> entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Unit> release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Operation<int> read = Cache.Entry("parts", "cost", s_number).GetOrAdd(() =>
            from number in calls.SwapIO(static n => n + 1)
            from signal in IO.lift(() => entered.TrySetResult(number))
            from allowed in IO.liftAsync(env => release.Task.WaitAsync(env.Token))
            select number, new CacheEntryPolicy(Tags: ["estimate"]));

        await using (Store first = await address.Open(s_now).RunAsync(token))
        await using (Store second = await address.Open(s_now).RunAsync(token)) {
            Task<int> loading = first.Run(read).RunAsync(token).AsTask();
            Task<int> started = await Task.WhenAny(loading, entered.Task).WaitAsync(token);
            Assert.Same(entered.Task, started);
            Task<int> waiting = second.Run(read).RunAsync(token).AsTask();
            release.SetResult(unit);
            int[] results = await Task.WhenAll(loading, waiting);
            Assert.Equal([1, 1], results);
            _ = await second.Run(Cache.EvictTags("parts", "estimate").In(new Scope.Batch())).RunAsync(token);
        }

        await using Store reopened = await address.Open(s_now).RunAsync(token);
        Assert.Equal(2, await reopened.Run(read).RunAsync(token));
        Assert.Equal(2, calls.Value);
    }

    [Fact]
    public async Task CachePrefixesThatDifferOnlyWhereARegionBeginsKeepSeparateValues() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress isolated = Evicting();
        ValkeyAddress shorter = isolated with { KeyPrefix = $"{isolated.KeyPrefix}a" };
        ValkeyAddress longer = shorter with { KeyPrefix = $"{shorter.KeyPrefix}b" };
        await using Store first = await shorter.Open(s_now).RunAsync(token);
        await using Store second = await longer.Open(s_now).RunAsync(token);
        Assert.Equal(1, await first.Run(Cache.Entry("bc", "x", s_number).GetOrAdd(static () => IO.pure(1))).RunAsync(token));
        Assert.Equal(2, await second.Run(Cache.Entry("c", "x", s_number).GetOrAdd(static () => IO.pure(2))).RunAsync(token));
    }

    [Fact]
    public async Task EvictingADefaultTagCannotResurrectAValueOrInvalidateAnotherPrefix() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = Evicting() with { Mode = new ValkeyMode.Cache(new CacheEntryPolicy(Tags: ["default"])) };
        ValkeyAddress other = address with { KeyPrefix = Evicting().KeyPrefix };
        Atom<int> loads = Atom(0);
        Operation<int> read = Cache.Entry("part:one", "cost", s_number).GetOrAdd(() => loads.SwapIO(static n => n + 1), new CacheEntryPolicy(Tags: ["manual"]));
        await using (Store first = await address.Open(s_now).RunAsync(token))
        await using (Store neighbor = await other.Open(s_now).RunAsync(token)) {
            _ = await first.Run(read).RunAsync(token);
            _ = await neighbor.Run(read).RunAsync(token);
            _ = await first.Run(Cache.EvictTags("part:one", "default")).RunAsync(token);
        }

        await using Store reopened = await address.Open(s_now).RunAsync(token);
        await using Store untouched = await other.Open(s_now).RunAsync(token);
        Assert.Equal(2, await untouched.Run(read).RunAsync(token));
        Assert.Equal(3, await reopened.Run(read).RunAsync(token));
    }
}
