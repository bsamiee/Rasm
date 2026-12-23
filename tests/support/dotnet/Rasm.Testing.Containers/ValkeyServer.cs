using Testcontainers.Redis;
using Testcontainers.Xunit;
using Xunit.Sdk;

namespace Rasm.Testing.Containers;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class ValkeyServer(IMessageSink sink, params string[] settings) : ContainerFixture<RedisBuilder, RedisContainer>(sink) {
    public string ConnectionString => Container.GetConnectionString();

    protected override RedisBuilder Configure() => new RedisBuilder(ContainerImages.Pinned("valkey")).WithCommand(settings);
}

public sealed class DurableValkey(IMessageSink sink) : ValkeyServer(sink, "--appendonly", "yes");

public sealed class EvictingValkey(IMessageSink sink) : ValkeyServer(sink, "--maxmemory-policy", "allkeys-lru");
