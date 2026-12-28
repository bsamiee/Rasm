using NodaTime;
using Rasm.Databases.TieredCache;
using Rasm.Databases.Valkey;
using Rasm.Storage.Caching;
using Rasm.Storage.Documents;
using Rasm.Storage.Remote;
using Rasm.Storage.Serialization;
using Rasm.Storage.Tests.Caching;
using Rasm.Storage.Tests.Contracts;
using Rasm.Storage.Watching;
using Rasm.Testing;
using Rasm.Testing.Containers;
using Xunit;

namespace Rasm.Storage.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class ValkeyFixture : ICollectionFixture<DurableValkey>, ICollectionFixture<EvictingValkey>;

file static class Addresses {
    extension(DurableValkey server) {
        internal ValkeyAddress Address() => new(server.ConnectionString, new ValkeyMode.DurableKeyValue(), $"{Guid.NewGuid():N}:");
    }

    extension(EvictingValkey server) {
        internal ValkeyAddress Address() => new(server.ConnectionString, new ValkeyMode.Cache(), $"{Guid.NewGuid():N}:");
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<ValkeyFixture>]
public sealed class ValkeyDocumentTests(DurableValkey server) : DocumentTests {
    protected override ValueTask<StoreAddress> AddressAsync() => ValueTask.FromResult<StoreAddress>(server.Address());
}

[Collection<ValkeyFixture>]
public sealed class NoticeTests(DurableValkey server, Fixtures fixtures) {
    [Fact(Timeout = 30000)]
    public async Task ARemoteWatchStartsWithInvalidationAndFiltersChangesWithoutDroppingChannelMessages() {
        CancellationToken token = TestContext.Current.CancellationToken;
        IO<Instant> now = IO.pure(Instant.FromUnixTimeSeconds(1));
        ValkeyAddress address = server.Address();
        RemoteAddress endpoint = await Wire.ServeAsync(fixtures, address, now, RemoteCatalog.Empty);
        await using Store remote = await endpoint.Open(now).RunAsync(token);
        await using Store publisher = await address.Open(now).RunAsync(token);
        Source<ChangeNotice> feed = await remote.Run(ChangeNotice.Watch("jobs", "pending")).RunAsync(token);
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        Seq<ChangeNotice> notices = await feed.ReduceIO(Seq<ChangeNotice>(), (seen, change) => seen.Count switch {
            0 => from ignored in publisher.Run(new DocumentSet<int>("jobs", codec).Put("done", 1))
                 from match in publisher.Run(new DocumentSet<int>("jobs", codec).Put("pending-a", 2))
                 from message in publisher.Run(ChangeNotice.Publish("jobs", "finish"))
                 select Reduced.Continue(seen.Add(change)),
            1 => IO.pure(Reduced.Continue(seen.Add(change))),
            _ => IO.pure(Reduced.Done(seen.Add(change))),
        }).RunAsync(token);
        Assert.Equal(Seq(ChangeKind.Invalidated, ChangeKind.Upserted, ChangeKind.Channel), notices.Map(static change => change.Kind));
        Assert.Equal("pending-a", notices[1].Key);
        Assert.Equal(Some("finish"), notices[2].Data);
    }
}

[Collection<ValkeyFixture>]
public sealed class ValkeyValueTests(DurableValkey server, EvictingValkey evicting) : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => ValueTask.FromResult<StoreAddress>(server.Address());

    [Fact]
    public async Task AnEvictingServerCannotBeOpenedAsDurableStorageOrViceVersa() {
        ValkeyAddress durable = server.Address();
        ValkeyAddress cache = evicting.Address();
        _ = await Expect.FailReasonAsync((durable with { Mode = cache.Mode }).Open(Now), StorageReason.Invalid);
        _ = await Expect.FailReasonAsync((cache with { Mode = durable.Mode }).Open(Now), StorageReason.Invalid);
    }

    [Fact]
    public async Task MatchingInABatchRefusesTheWholePlanBeforeAnEarlierWriteCanLand() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await server.Address().Open(Now).RunAsync(token);
        Revision current = await store.Run(KeyValue.Set("counts", "held", 3, Number)).RunAsync(token);
        Operation<Revision> create = KeyValue.Set("counts", "new", 2, Number);
        Operation<Revision> conditional = KeyValue.Set("counts", "held", 7, Number, new Precondition.Matching(current));
        Operation<Revision> batch = Operation.Apply(create.Map<Func<Revision, Revision>>(static _ => static stamp => stamp), conditional).As().In(new Scope.Batch());
        _ = Expect.FailedReason(store.Check(batch), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(batch), StorageReason.Unsupported);
        Assert.Equal(Seq("held"), await store.Run(KeyValue.Scan("counts")).RunAsync(token));
        Assert.Equal((3, current), Assert.Single((await store.Run(KeyValue.Get("counts", "held", Number)).RunAsync(token)).ToSeq()));
    }

    [Fact]
    public async Task ATransactionMergesPendingRemovalsAndInsertionsBeforeLimitingThePage() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await server.Address().Open(Now).RunAsync(token);
        _ = await store.Run(Seq("a", "b", "e", "f").Traverse(key => KeyValue.Set("counts", key, 1, Number)).As()).RunAsync(token);
        Seq<string> page = await store.Run(Operation.Transaction(tx =>
            from removed in tx.Run(KeyValue.Remove("counts", "a"))
            from dropped in tx.Run(KeyValue.Remove("counts", "b"))
            from inserted in tx.Run(KeyValue.Set("counts", "c", 2, Number))
            from keys in tx.Run(KeyValue.Scan("counts", new Page(Limit: 2)))
            select keys)).RunAsync(token);

        Assert.Equal(Seq("c", "e"), page);
        Assert.Equal(Seq("c", "e", "f"), await store.Run(KeyValue.Scan("counts")).RunAsync(token));
    }
}

[Collection<ValkeyFixture>]
public sealed class DistributedTieredCacheTests(EvictingValkey server) : CacheTests {
    protected override StoreAddress Address {
        get {
            ValkeyAddress backend = server.Address();
            return new TieredCacheAddress(Guid.NewGuid().ToString("N"), (backend.Configuration, backend.KeyPrefix));
        }
    }

    [Fact]
    public async Task AJsonDistributedTierCannotPromiseToPreserveABinaryCodec() {
        await using Store store = await Address.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Cache.Entry("region", "entry", new StoreCodec<int>.MsgPack()).GetOrAdd(static () => IO.pure(1))), StorageReason.Unsupported);
    }
}

[Collection<ValkeyFixture>]
public sealed class ValkeyCacheTests(EvictingValkey server, Fixtures fixtures) : CacheTests {
    protected override StoreAddress Address => server.Address();

    [Fact]
    public async Task ARemoteCacheCanEvictStringKeysInABatchWithoutAcceptingTheCallersFactory() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = Address;
        IO<Instant> now = IO.pure(Instant.FromUnixTimeSeconds(1));
        RemoteAddress endpoint = await Wire.ServeAsync(fixtures, address, now, RemoteCatalog.Empty);
        await using Store remote = await endpoint.Open(now).RunAsync(token);
        await using Store local = await address.Open(now).RunAsync(token);
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        Operation<int> load = Cache.Entry("tiles", "one", codec).GetOrAdd(static () => IO.pure(1));
        _ = await local.Run(load).RunAsync(token);
        _ = Expect.FailedReason(local.Check(load.In(new Scope.Batch())), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(load), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Cache.Remove("tiles", 1)), StorageReason.Unsupported);
        _ = await remote.Run(Cache.Remove("tiles", "one").In(new Scope.Batch())).RunAsync(token);
        Assert.Equal(2, await local.Run(Cache.Entry("tiles", "one", codec).GetOrAdd(static () => IO.pure(2))).RunAsync(token));
    }

    [Fact]
    public async Task DistributedBytesCannotBeDecodedUnderADifferentCodecOnAnotherConnection() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = Address;
        IO<Instant> now = IO.pure(Instant.FromUnixTimeSeconds(1));
        await using (Store producer = await address.Open(now).RunAsync(token))
            _ = await producer.Run(Cache.Entry("region", "entry", new StoreCodec<int>.MsgPack()).GetOrAdd(static () => IO.pure(49))).RunAsync(token);

        await using Store consumer = await address.Open(now).RunAsync(token);
        _ = await Expect.FailReasonAsync(consumer.Run(Cache.Entry("region", "entry", Json).GetOrAdd(static () => IO.pure(2))), StorageReason.Unreadable);
    }
}
