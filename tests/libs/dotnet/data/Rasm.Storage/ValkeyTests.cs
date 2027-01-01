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
public sealed class ValkeyDocumentTests(DurableValkey server) : DocumentTests(_ => ValueTask.FromResult<StoreAddress>(server.Address()));

[Collection<ValkeyFixture>]
public sealed class NoticeTests(DurableValkey server, Fixtures fixtures) {
    [Fact(Timeout = 30000)]
    public async Task ARemoteWatchStartsWithInvalidationAndFiltersChangesWithoutDroppingChannelMessages() {
        ValkeyAddress address = server.Address();
        RemoteAddress endpoint = await Wire.ServeAsync(fixtures, address, StoreTests.FixedTime, RemoteCatalog.Empty);
        await using Store remote = await endpoint.Open(StoreTests.FixedTime).RunTestAsync();
        await using Store publisher = await address.Open(StoreTests.FixedTime).RunTestAsync();
        Source<ChangeNotice> feed = await remote.Run(ChangeNotice.Watch("jobs", "pending")).RunTestAsync();
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        Seq<ChangeNotice> notices = await feed.ReduceIO(Seq<ChangeNotice>(), (seen, change) => seen.Count switch {
            0 => from ignored in publisher.Run(new DocumentSet<int>("jobs", codec).Put("done", 1))
                 from match in publisher.Run(new DocumentSet<int>("jobs", codec).Put("pending-a", 2))
                 from message in publisher.Run(ChangeNotice.Publish("jobs", "finish"))
                 select Reduced.Continue(seen.Add(change)),
            1 => IO.pure(Reduced.Continue(seen.Add(change))),
            _ => IO.pure(Reduced.Done(seen.Add(change))),
        }).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(Seq(ChangeKind.Invalidated, ChangeKind.Upserted, ChangeKind.Channel), notices.Map(static change => change.Kind));
        Assert.Equal("pending-a", notices[1].Key);
        Assert.Equal(Some("finish"), notices[2].Data);
    }
}

[Collection<ValkeyFixture>]
public sealed class ValkeyValueTests(DurableValkey server, EvictingValkey evicting) : ValueTests(_ => ValueTask.FromResult<StoreAddress>(server.Address())) {
    [Fact]
    public async Task AnEvictingServerCannotBeOpenedAsDurableStorageOrViceVersa() {
        ValkeyAddress durable = server.Address();
        ValkeyAddress cache = evicting.Address();
        _ = await Expect.FailReasonAsync((durable with { Mode = cache.Mode }).Open(Now), StorageReason.Invalid);
        _ = await Expect.FailReasonAsync((cache with { Mode = durable.Mode }).Open(Now), StorageReason.Invalid);
    }

    [Fact]
    public async Task MatchingInABatchRefusesTheWholePlanBeforeAnEarlierWriteCanLand() {
        await using Store store = await OpenAsync();
        Revision current = await store.Run(KeyValue.Set("counts", "held", 3, Number)).RunTestAsync();
        Operation<Revision> create = KeyValue.Set("counts", "new", 2, Number);
        Operation<Revision> conditional = KeyValue.Set("counts", "held", 7, Number, new Precondition.Matching(current));
        Operation<Revision> batch = Operation.Apply(create.Map<Func<Revision, Revision>>(static _ => static stamp => stamp), conditional).As().In(new Scope.Batch());
        _ = Expect.FailedReason(store.Check(batch), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(batch), StorageReason.Unsupported);
        Assert.Equal(Seq("held"), await store.Run(KeyValue.Scan("counts")).RunTestAsync());
        Assert.Equal((3, current), Assert.Single((await store.Run(KeyValue.Get("counts", "held", Number)).RunTestAsync()).ToSeq()));
    }

    [Fact]
    public async Task ATransactionMergesPendingRemovalsAndInsertionsBeforeLimitingThePage() {
        await using Store store = await OpenAsync();
        _ = await store.Run(Seq("a", "b", "e", "f").Traverse(key => KeyValue.Set("counts", key, 1, Number)).As()).RunTestAsync();
        Seq<string> page = await store.Run(Operation.Transaction(tx =>
            from removed in tx.Run(KeyValue.Remove("counts", "a"))
            from dropped in tx.Run(KeyValue.Remove("counts", "b"))
            from inserted in tx.Run(KeyValue.Set("counts", "c", 2, Number))
            from keys in tx.Run(KeyValue.Scan("counts", new Page(Limit: 2)))
            select keys)).RunTestAsync();

        Assert.Equal(Seq("c", "e"), page);
        Assert.Equal(Seq("c", "e", "f"), await store.Run(KeyValue.Scan("counts")).RunTestAsync());
    }
}

[Collection<ValkeyFixture>]
public sealed class DistributedTieredCacheTests(EvictingValkey server) : CacheTests(() => {
    ValkeyAddress backend = server.Address();
    return new TieredCacheAddress(Guid.NewGuid().ToString("N"), (backend.Configuration, backend.KeyPrefix));
}) {
    [Fact]
    public async Task AJsonDistributedTierCannotPromiseToPreserveABinaryCodec() {
        await using Store store = await OpenAsync();
        _ = Expect.FailedReason(store.Check(Cache.Entry("region", "entry", Number).GetOrAdd(static () => IO.pure(1))), StorageReason.Unsupported);
    }
}

[Collection<ValkeyFixture>]
public sealed class ValkeyCacheTests(EvictingValkey server, Fixtures fixtures) : CacheTests(server.Address) {
    [Fact]
    public async Task ARemoteCacheCanEvictStringKeysInABatchWithoutAcceptingTheCallersFactory() {
        StoreAddress address = await AddressAsync();
        RemoteAddress endpoint = await Wire.ServeAsync(fixtures, address, Now, RemoteCatalog.Empty);
        await using Store remote = await endpoint.Open(Now).RunTestAsync();
        await using Store local = await address.Open(Now).RunTestAsync();
        Operation<int> load = Cache.Entry("tiles", "one", Number).GetOrAdd(static () => IO.pure(1));
        _ = await local.Run(load).RunTestAsync();
        _ = Expect.FailedReason(local.Check(load.In(new Scope.Batch())), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(load), StorageReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Cache.Remove("tiles", 1)), StorageReason.Unsupported);
        _ = await remote.Run(Cache.Remove("tiles", "one").In(new Scope.Batch())).RunTestAsync();
        Assert.Equal(2, await local.Run(Cache.Entry("tiles", "one", Number).GetOrAdd(static () => IO.pure(2))).RunTestAsync());
    }

    [Fact]
    public async Task DistributedBytesCannotBeDecodedUnderADifferentCodecOnAnotherConnection() {
        StoreAddress address = await AddressAsync();
        await using (Store producer = await address.Open(Now).RunTestAsync())
            _ = await producer.Run(Cache.Entry("region", "entry", Number).GetOrAdd(static () => IO.pure(49))).RunTestAsync();

        await using Store consumer = await address.Open(Now).RunTestAsync();
        _ = await Expect.FailReasonAsync(consumer.Run(Cache.Entry("region", "entry", Json).GetOrAdd(static () => IO.pure(2))), StorageReason.Unreadable);
    }
}
