using NodaTime;
using Rasm.Data.Server.Caching;
using Rasm.Data.Tests.Contracts;
using Rasm.Testing;
using Testcontainers.Redis;
using Xunit;

namespace Rasm.Data.Tests;

[CollectionDefinition]
public sealed class ValkeyCollection : ICollectionFixture<ValkeyServers>;

public sealed class ValkeyServers : IAsyncLifetime {
    private readonly RedisContainer _durable = new RedisBuilder("valkey/valkey:latest").Build();
    private readonly RedisContainer _evicting = new RedisBuilder("valkey/valkey:latest")
        .WithCommand("valkey-server", "--maxmemory-policy", "allkeys-lru").Build();

    public ValkeyAddress Durable => new(_durable.GetConnectionString(), new ValkeyMode.DurableKeyValue(), $"{Guid.NewGuid():N}:");
    public ValkeyAddress Evicting => new(_evicting.GetConnectionString(), new ValkeyMode.Cache(), $"{Guid.NewGuid():N}:");

    public async ValueTask InitializeAsync() => await Task.WhenAll(_durable.StartAsync(TestContext.Current.CancellationToken), _evicting.StartAsync(TestContext.Current.CancellationToken));

    public async ValueTask DisposeAsync() => await Task.WhenAll(_durable.DisposeAsync().AsTask(), _evicting.DisposeAsync().AsTask());
}

[Collection<ValkeyCollection>]
public sealed class ValkeyDocumentTests(ValkeyServers servers) : DocumentTests {
    protected override ValueTask<StoreAddress> AddressAsync() => ValueTask.FromResult<StoreAddress>(servers.Durable);
}

[Collection<ValkeyCollection>]
public sealed class ValkeyValueTests(ValkeyServers servers) : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => ValueTask.FromResult<StoreAddress>(servers.Durable);

    [Fact]
    public async Task AnEvictingServerCannotBeOpenedAsDurableStorageOrViceVersa() {
        ValkeyAddress durable = servers.Durable;
        ValkeyAddress cache = servers.Evicting;
        IO<Instant> now = IO.pure(Instant.FromUnixTimeSeconds(1));
        _ = await Expect.FailReasonAsync((durable with { Mode = cache.Mode }).Open(now), DataReason.Invalid);
        _ = await Expect.FailReasonAsync((cache with { Mode = durable.Mode }).Open(now), DataReason.Invalid);
    }

    [Fact]
    public async Task ATransactionMergesPendingRemovalsAndInsertionsBeforeLimitingThePage() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await servers.Durable.Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        _ = await store.Run(KeyValue.Set("counts", "a", 1, codec)).RunAsync(token);
        _ = await store.Run(KeyValue.Set("counts", "c", 3, codec)).RunAsync(token);
        Seq<string> page = await store.Run(Op.Transaction(tx =>
            from removed in tx.Run(KeyValue.Remove("counts", "a"))
            from inserted in tx.Run(KeyValue.Set("counts", "b", 2, codec))
            from keys in tx.Run(KeyValue.Scan("counts", new Page(Limit: 1)))
            select keys)).RunAsync(token);

        Assert.Equal(Seq("b"), page);
        Assert.Equal(Seq("b", "c"), await store.Run(KeyValue.Scan("counts")).RunAsync(token));
    }
}

[Collection<ValkeyCollection>]
public sealed class ValkeyCacheTests(ValkeyServers servers) : CacheTests {
    protected override StoreAddress Address => servers.Evicting;

    [Fact]
    public async Task DistributedBytesCannotBeDecodedUnderADifferentCodecOnAnotherConnection() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = Address;
        IO<Instant> now = IO.pure(Instant.FromUnixTimeSeconds(1));
        await using (Store producer = await address.Open(now).RunAsync(token)) {
            _ = await producer.Run(Cache.GetOrAdd("region", "entry", static () => IO.pure(1), new StoreCodec<int>.MsgPack())).RunAsync(token);
        }
        await using Store consumer = await address.Open(now).RunAsync(token);
        StoreCodec<int> json = StoreCodec.Json<int>(StoreCodec.JsonOptions(new System.Text.Json.Serialization.Metadata.DefaultJsonTypeInfoResolver()));
        _ = await Expect.FailReasonAsync(consumer.Run(Cache.GetOrAdd("region", "entry", static () => IO.pure(2), json)), DataReason.Unreadable);
    }
}
