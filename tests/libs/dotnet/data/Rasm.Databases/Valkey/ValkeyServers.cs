using Rasm.Databases.Valkey;
using Rasm.Testing;
using Testcontainers.Redis;
using Xunit;

namespace Rasm.Databases.Tests.Valkey;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class ValkeyServers : IAsyncLifetime {
    private readonly RedisContainer _durable;
    private readonly RedisContainer _evicting;

    public ValkeyServers() {
        RedisBuilder server = new(ContainerImages.Pinned("valkey"));
        _durable = server.WithCommand("valkey-server", "--appendonly", "yes").Build();
        _evicting = server.WithCommand("valkey-server", "--maxmemory-policy", "allkeys-lru").Build();
    }

    public ValkeyAddress Durable() => new(_durable.GetConnectionString(), new ValkeyMode.DurableKeyValue(), $"{Guid.NewGuid():N}:");

    public ValkeyAddress Evicting() => new(_evicting.GetConnectionString(), new ValkeyMode.Cache(), $"{Guid.NewGuid():N}:");

    public ValueTask InitializeAsync() => new(Task.WhenAll(_durable.StartAsync(TestContext.Current.CancellationToken), _evicting.StartAsync(TestContext.Current.CancellationToken)));

    public ValueTask DisposeAsync() => new(Task.WhenAll(_durable.DisposeAsync().AsTask(), _evicting.DisposeAsync().AsTask()));
}
