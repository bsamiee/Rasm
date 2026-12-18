using Rasm.Data.Server.Valkey;
using Testcontainers.Redis;
using Xunit;

namespace Rasm.Data.Server.Tests;

public sealed class ValkeyServers : IAsyncLifetime {
    private readonly RedisContainer _durable;
    private readonly RedisContainer _evicting;

    public ValkeyServers() {
        RedisBuilder server = new("valkey/valkey:9.2.2@sha256:1789cb9924bde095461d6d1f4543deefa5929aaff7808a86f4b8f0f275a60b91");
        _durable = server.Build();
        _evicting = server.WithCommand("valkey-server", "--maxmemory-policy", "allkeys-lru").Build();
    }

    public ValkeyAddress Durable() => new(_durable.GetConnectionString(), new ValkeyMode.DurableKeyValue(), $"{Guid.NewGuid():N}:");

    public ValkeyAddress Evicting() => new(_evicting.GetConnectionString(), new ValkeyMode.Cache(), $"{Guid.NewGuid():N}:");

    public ValueTask InitializeAsync() => new(Task.WhenAll(_durable.StartAsync(TestContext.Current.CancellationToken), _evicting.StartAsync(TestContext.Current.CancellationToken)));

    public ValueTask DisposeAsync() => new(Task.WhenAll(_durable.DisposeAsync().AsTask(), _evicting.DisposeAsync().AsTask()));
}
