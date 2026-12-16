using CsCheck;
using NodaTime;
using Rasm.Data.Server.Caching;
using Rasm.Testing;
using StackExchange.Redis;
using Testcontainers.Redis;
using Testcontainers.Xunit;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Data.Server.Tests;

public sealed class Valkey(IMessageSink sink) : ContainerFixture<RedisBuilder, RedisContainer>(sink) {
    protected override RedisBuilder Configure() => new("valkey/valkey:9.2.2");

    public ValkeyAddress Address => new(Container.GetConnectionString(), new ValkeyMode.DurableKeyValue(), $"{Guid.NewGuid():N}:");
}

public sealed class ValkeyTests(Valkey server) : IClassFixture<Valkey> {
    private static readonly IO<Instant> s_now = IO.lift(SystemClock.Instance.GetCurrentInstant);
    private static readonly StoreCodec<int> s_number = new StoreCodec<int>.MsgPack();

    [Fact]
    public async Task AConcurrentChangeToAReadKeyAbortsTheWholeTransactionWithoutReplayingTheCallback() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = server.Address;
        await using Store reader = await address.Open(s_now).RunAsync(token);
        await using Store writer = await address.Open(s_now).RunAsync(token);
        _ = await reader.Run(KeyValue.Set("orders", "total", 10, s_number)).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Op<Revision> transaction = Op.Transaction(inner =>
            from attempt in attempts.SwapIO(static n => n + 1)
            from prior in inner.Run(KeyValue.Get("orders", "total", s_number))
            from pending in inner.Run(KeyValue.Set("orders", "pending", prior.Map(static row => row.Value).IfNone(0), s_number))
            from changed in writer.Run(KeyValue.Set("orders", "total", 11, s_number))
            from approved in inner.Run(Document.Put("orders", "approved", attempt, s_number))
            select approved);
        await Expect.FailReasonAsync(reader.Run(transaction), DataReason.Contended);
        Assert.Equal(1, attempts.Value);
        await using ConnectionMultiplexer connection = await ConnectionMultiplexer.ConnectAsync(address.Configuration);
        IDatabase database = connection.GetDatabase();
        Assert.Equal(0L, await database.KeyExistsAsync([
            $"{address.KeyPrefix}doc:{{orders}}:approved", $"{address.KeyPrefix}kv:{{orders}}:pending", $"{address.KeyPrefix}idx:doc:{{orders}}",
        ]));
        Assert.Equal(["total"], (await database.SortedSetRangeByRankAsync($"{address.KeyPrefix}idx:kv:{{orders}}")).Select(static value => value.ToString()));
        Assert.Equal(11, Assert.Single((await reader.Run(KeyValue.Get("orders", "total", s_number)).RunAsync(token)).ToSeq()).Value);
    }

    [Fact]
    public async Task LexicalPagesFillPastExpiredIndexMembersAndPruneThemWithoutTouchingNeighbors() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = server.Address;
        await using Store store = await address.Open(s_now).RunAsync(token);
        await using ConnectionMultiplexer connection = await ConnectionMultiplexer.ConnectAsync(address.Configuration);
        IDatabase raw = connection.GetDatabase();
        await Gen.Select(Gen.Int[17, 50], Gen.Int[1, 5], Gen.OneOf("café/", "ر/", "a[*]/")).SampleAsync(async (expired, limit, prefix) => {
            string space = Guid.NewGuid().ToString("N");
            RedisKey index = $"{address.KeyPrefix}idx:kv:{{{space}}}";
            string[] live = [.. Enumerable.Range(1, 6).Select(i => $"{prefix}b{i}"), "終"];
            await Task.WhenAll(live.Select(key => store.Run(KeyValue.Set(space, key, 1, s_number)).RunAsync(token).AsTask()));
            SortedSetEntry[] ghosts = [.. Enumerable.Range(0, expired).Select(i => new SortedSetEntry($"{prefix}a{i}", 0))];
            _ = await raw.SortedSetAddAsync(index, ghosts);
            Seq<string> page = await store.Run(KeyValue.Scan(space, new Page(prefix, prefix, limit))).RunAsync(token);
            Assert.Equal(live.Where(key => key.StartsWith(prefix, StringComparison.Ordinal)).Order(StringComparer.Ordinal).Take(limit), page.AsEnumerable());
            _ = await store.Run(KeyValue.Get(space, live[0], s_number)).RunAsync(token);
            Assert.Equal(live.Order(StringComparer.Ordinal), (await raw.SortedSetRangeByRankAsync(index)).Select(static key => key.ToString()));
        }, iter: 12, threads: 1);
    }

    [Fact(Timeout = 30_000)]
    public async Task OnlySuccessfulBatchedWritesPublishAndNoOtherKeyPrefixLeaksThroughTheSubscription() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = server.Address;
        await using Store reader = await address.Open(s_now).RunAsync(token);
        await using Store writer = await address.Open(s_now).RunAsync(token);
        await using Store neighbor = await server.Address.Open(s_now).RunAsync(token);
        _ = await writer.Run(KeyValue.Set("orders", "taken", 1, s_number)).RunAsync(token);
        Source<ChangeNotice> watch = await reader.Run(ChangeNotice.Watch("orders")).RunAsync(token);
        IO<Unit> publish = IO.liftAsync(async env => {
            _ = await neighbor.Run(KeyValue.Set("orders", "unrelated", 2, s_number)).RunAsync(env.Token);
            await Expect.FailReasonAsync(writer.Run(KeyValue.Set("orders", "taken", 3, s_number, new Precondition.Absent()).In(new Scope.Batch())), DataReason.Taken);
            _ = await writer.Run(KeyValue.Set("orders", "accepted", 4, s_number, new Precondition.Absent()).In(new Scope.Batch())).RunAsync(env.Token);
            _ = await writer.Run(ChangeNotice.Publish("orders", "done")).RunAsync(env.Token);
            return unit;
        });
        var keys = await watch.ReduceIO(Seq<string>(), (seen, notice) => notice.Kind switch {
            ChangeKind.Invalidated => publish.Map(_ => Reduced.Continue(seen)),
            ChangeKind.Channel => IO.pure(Reduced.Done(seen)),
            _ => IO.pure(Reduced.Continue(seen.Add(notice.Key))),
        }).RunAsync(token);
        Assert.Equal(Seq("accepted"), keys);
    }

    [Fact(Timeout = 30_000)]
    public async Task IndependentClientsShareOneFillAndTagEvictionSurvivesReopeningBothConnections() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ValkeyAddress address = server.Address with { Mode = new ValkeyMode.Cache() };
        await using ConnectionMultiplexer admin = await ConnectionMultiplexer.ConnectAsync(address.Configuration, static options => options.AllowAdmin = true);
        IServer host = Assert.Single(admin.GetServers());
        await host.ConfigSetAsync("maxmemory-policy", "allkeys-lru");
        try {
            Atom<int> calls = Atom(0);
            TaskCompletionSource<int> entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
            TaskCompletionSource<Unit> release = new(TaskCreationOptions.RunContinuationsAsynchronously);
            Op<int> read = Cache.GetOrAdd("parts", "cost", () =>
                from number in calls.SwapIO(static n => n + 1)
                from signal in IO.lift(() => entered.TrySetResult(number))
                from allowed in IO.liftAsync(env => release.Task.WaitAsync(env.Token))
                select number, s_number, new CacheEntryPolicy(Tags: ["estimate"]));

            await using (Store first = await address.Open(s_now).RunAsync(token))
            await using (Store second = await address.Open(s_now).RunAsync(token)) {
                Task<int> loading = first.Run(read).RunAsync(token).AsTask();
                _ = await Task.WhenAny(loading, entered.Task).WaitAsync(token);
                Task<int> waiting = second.Run(read).RunAsync(token).AsTask();
                release.SetResult(unit);
                Assert.Equal([1, 1], await Task.WhenAll(loading, waiting));
                _ = await second.Run(Cache.EvictTag("parts", "estimate").In(new Scope.Batch())).RunAsync(token);
            }

            await using Store reopened = await address.Open(s_now).RunAsync(token);
            Assert.Equal(2, await reopened.Run(read).RunAsync(token));
            Assert.Equal(2, calls.Value);
        }
        finally {
            await host.ConfigSetAsync("maxmemory-policy", "noeviction");
        }
    }
}
