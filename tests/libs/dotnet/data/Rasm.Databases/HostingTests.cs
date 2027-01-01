using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Databases.Postgres;
using Rasm.Databases.Tests.Postgres;
using Rasm.Databases.TieredCache;
using Rasm.Storage.Caching;
using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Testing;
using Rasm.Traversals;
using Xunit;

namespace Rasm.Databases.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class Schemas {
    extension(StoreAddress address) {
        internal ValueTask<Store> ReconciledAsync(IO<Instant> now, SchemaMode mode = SchemaMode.ApplySafe)
            => address.Open(now).Transferring(store => store.Run(StoreSchema.Reconcile(mode)).Map(_ => store)).RunTestAsync();
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class HostingTests(PostgresCluster cluster) {
    [Fact]
    public async Task HostedValuesExpireExactlyWhenTheRegisteredClockReachesTheirDeadline() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.DatabaseAsync();
        FakeTimeProvider clock = new();
        HostApplicationBuilder builder = Host.CreateEmptyApplicationBuilder(settings: null);
        builder.Services.AddSingleton<TimeProvider>(clock).AddStore(address);
        using IHost host = builder.Build();
        await host.StartAsync(token);
        Store store = host.Services.GetRequiredService<Store>();
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        StoreCodec<int> number = new StoreCodec<int>.MsgPack();
        _ = await store.Run(KeyValue.Set("holds", "seat", 1, number, expiry: NodaTime.Duration.FromMinutes(1))).RunAsync(token);
        Operation<Revision> take = KeyValue.Set("holds", "seat", 2, number, new Precondition.Absent());
        clock.Advance(TimeSpan.FromMinutes(1) - TimeSpan.FromMicroseconds(1));
        _ = await Expect.FailReasonAsync(store.Run(take), StorageReason.Taken);
        clock.Advance(TimeSpan.FromMicroseconds(1));
        _ = await store.Run(take).RunAsync(token);
        await host.StopAsync(token);
    }

    [Fact]
    public async Task HybridEvictionInvalidatesOnlyTheStoreRegisteredWithIt() {
        CancellationToken token = TestContext.Current.CancellationToken;
        HostApplicationBuilder builder = Host.CreateEmptyApplicationBuilder(settings: null);
        builder.Services.AddOpenTelemetry().WithTracing();
        TieredCacheAddress local = new("local");
        TieredCacheAddress neighbor = new("neighbor");
        string sharedKey = Guid.NewGuid().ToString("N");
        string independentKey = Guid.NewGuid().ToString("N");
        builder.Services.AddSingleton(TimeProvider.System).AddTieredCache(local, key: sharedKey).AddTieredCache(neighbor).AddStore(local, independentKey);
        using IHost host = builder.Build();
        await host.StartAsync(token);
        Store first = host.Services.GetRequiredKeyedService<Store>(sharedKey);
        Store second = host.Services.GetRequiredKeyedService<Store>(neighbor.Name);
        Store independent = host.Services.GetRequiredKeyedService<Store>(independentKey);
        HybridCache hybrid = host.Services.GetRequiredKeyedService<HybridCache>(sharedKey);
        Atom<int> fills = Atom(0);
        Operation<int> read = Cache.Entry("parts", "cost", new StoreCodec<int>.MsgPack()).GetOrAdd(() => fills.SwapIO(static n => n + 1));
        _ = await first.Run(read).RunAsync(token);
        _ = await second.Run(read).RunAsync(token);
        Assert.Equal(3, await independent.Run(read).RunAsync(token));
        await hybrid.RemoveByTagAsync("*", token);
        Assert.Equal(4, await first.Run(read).RunAsync(token));
        Assert.Equal(2, await second.Run(read).RunAsync(token));
        Assert.Equal(3, await independent.Run(read).RunAsync(token));
        await host.StopAsync(token);
    }
}
