using Rasm.Data.Server.Caching;
using Testcontainers.Redis;
using Xunit;

namespace Rasm.Testing;

public sealed class ValkeyServers : IAsyncLifetime {
    private readonly RedisContainer _durable = new RedisBuilder("valkey/valkey:9.2.2").Build();
    private readonly RedisContainer _evicting = new RedisBuilder("valkey/valkey:9.2.2")
        .WithCommand("valkey-server", "--maxmemory-policy", "allkeys-lru").Build();

    public ValkeyAddress Durable => new(_durable.GetConnectionString(), new ValkeyMode.DurableKeyValue(), $"{Guid.NewGuid():N}:");
    public ValkeyAddress Evicting => new(_evicting.GetConnectionString(), new ValkeyMode.Cache(), $"{Guid.NewGuid():N}:");

    public async ValueTask InitializeAsync() => await Task.WhenAll(
        _durable.StartAsync(TestContext.Current.CancellationToken), _evicting.StartAsync(TestContext.Current.CancellationToken));

    public async ValueTask DisposeAsync() => await Task.WhenAll(_durable.DisposeAsync().AsTask(), _evicting.DisposeAsync().AsTask());
}
