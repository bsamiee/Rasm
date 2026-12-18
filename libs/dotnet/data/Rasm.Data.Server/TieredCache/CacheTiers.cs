using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Medallion.Threading.Redis;
using Microsoft.Extensions.Caching.StackExchangeRedis;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
using Nerdbank.MessagePack;
using Rasm.Data.Server.Valkey;
using StackExchange.Redis;
using ZiggyCreatures.Caching.Fusion;
using ZiggyCreatures.Caching.Fusion.Backplane.StackExchangeRedis;
using ZiggyCreatures.Caching.Fusion.Internals;
using ZiggyCreatures.Caching.Fusion.Internals.Distributed;
using ZiggyCreatures.Caching.Fusion.Locking.Distributed;
using ZiggyCreatures.Caching.Fusion.Serialization;
using ZiggyCreatures.Caching.Fusion.Serialization.SystemTextJson;

[assembly: TypeShapeExtension(typeof(FusionCacheEntryMetadata), Marshaler = typeof(Rasm.Data.Server.TieredCache.MetadataMarshaler))]

namespace Rasm.Data.Server.TieredCache;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CacheTiers : System.IAsyncDisposable {

    // --- [LIFECYCLE]

    private static readonly NodaTime.Duration s_maxSpan = NodaTime.Duration.FromTimeSpan(TimeSpan.MaxValue);

    private readonly HashMap<string, AsyncLazy<ValkeyConnection>> _connections;

    private CacheTiers(TieredCacheAddress address, Option<ValkeyConnection> valkey) {
        ILoggerFactory loggers = address.Telemetry.Map(static held => held.Loggers).IfNone(NullLoggerFactory.Instance);
        Option<string> prefix = address.Distributed.Bind(static held => Optional(held.KeyPrefix)).Filter(static key => key.Length > 0);
        Option<string> backplane = address.Invalidation;
        string scope = Scoped(prefix, Scoped(address.Name, valkey.IsSome ? CodecKind.MsgPack.Key : CodecKind.Json.Key));
        FusionCacheOptions options = new() {
            CacheName = address.Name,
            CacheKeyPrefix = $"{scope}:",
            BackplaneChannelPrefix = scope,
            WaitForInitialBackplaneSubscribe = backplane.IsSome,
            DistributedCacheKeyModifierMode = CacheKeyModifierMode.Suffix,
            ReThrowOriginalExceptions = valkey.IsSome,
        };
        Valkey = valkey;
        DefaultPolicy = address.DefaultPolicy;
        options.DefaultEntryOptions = DefaultPolicy.Fold(options.DefaultEntryOptions.SetDurationInfinite(), Entry);
        _ = options.TagsDefaultEntryOptions.SetDurationInfinite().SetDistributedCacheDurationInfinite().SetFailSafe(isEnabled: true, maxDuration: TimeSpan.MaxValue);
        _ = valkey.Iter(_ => Seq(options.DefaultEntryOptions, options.TagsDefaultEntryOptions).Iter(static entry =>
            (entry.SetSkipMemoryCache().ReThrowDistributedCacheExceptions, entry.ReThrowSerializationExceptions) = (true, true)));
        Cache = new FusionCache(options, logger: loggers.CreateLogger<FusionCache>());
        _connections = valkey.IsSome
            ? HashMap<string, AsyncLazy<ValkeyConnection>>()
            : toHashMap((address.Distributed.Map(static held => held.Configuration).ToSeq() + backplane.ToSeq()).Distinct().Map(configuration => (
                configuration,
                new AsyncLazy<ValkeyConnection>(
                    () => ValkeyConnection.Open(
                            configuration,
                            static parsed => (parsed.AbortOnConnectFail, parsed.BacklogPolicy) = (false, BacklogPolicy.FailFast),
                            address.Telemetry)
                        .RunAsync(CancellationToken.None)
                        .AsTask(),
                    joinableTaskFactory: null))));
        _ = address.Distributed.Iter(held => {
            AsyncLazy<ValkeyConnection> connection = Connection(held.Configuration);
            FusionCacheSystemTextJsonSerializer json = new(new JsonSerializerOptions(address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions())) {
                TypeInfoResolverChain = { new DefaultJsonTypeInfoResolver() },
            });
            IFusionCacheSerializer serializer = valkey.IsSome ? new FusionCacheSerializer(json) : json;
            _ = Cache
                .SetupDistributedCache(new RedisCache(new RedisCacheOptions { ConnectionMultiplexerFactory = () => ConnectedAsync(connection) }), serializer)
                .SetupDistributedLocker(new CacheLocker(connection));
        });
        _ = backplane.Iter(configuration => Cache.SetupBackplane(new RedisBackplane(
            new RedisBackplaneOptions { ConnectionMultiplexerFactory = () => ConnectedAsync(Connection(configuration)) },
            loggers.CreateLogger<RedisBackplane>())));
    }

    internal IFusionCache Cache { get; }

    internal Option<ValkeyConnection> Valkey { get; }

    internal Option<CacheEntryPolicy> DefaultPolicy { get; }

    internal static Fin<CacheTiers> Create(TieredCacheAddress address, Option<ValkeyConnection> valkey = default)
        => address.DefaultPolicy.Traverse(static policy => policy.Validated()).As().Map(_ => new CacheTiers(address, valkey));

    public async ValueTask DisposeAsync() {
        try {
            Cache.Dispose();
        } finally {
            await Valkey.Match(
                Some: static held => held.DisposeAsync(),
                None: () => new ValueTask(Task.WhenAll(toSeq(_connections.Values).Map(static held => held.DisposeValueAsync())))).ConfigureAwait(false);
        }
    }

    private AsyncLazy<ValkeyConnection> Connection(string configuration)
        => Valkey.Match(
            Some: static held => new AsyncLazy<ValkeyConnection>(() => Task.FromResult(held), joinableTaskFactory: null),
            None: () => _connections[configuration]);

    private static async Task<IConnectionMultiplexer> ConnectedAsync(AsyncLazy<ValkeyConnection> connection)
        => (await connection.GetValueAsync(CancellationToken.None).ConfigureAwait(false)).Multiplexer;

    // --- [ENTRIES]

    internal static FusionCacheEntryOptions Entry(FusionCacheEntryOptions defaults, CacheEntryPolicy policy) {
        FusionCacheEntryOptions entry = defaults.Duplicate().SetFactoryTimeouts(policy.SoftTimeout.Map(Clamped).ToNullable(), policy.HardTimeout.Map(Clamped).ToNullable());
        _ = policy.Expiry.Iter(span => entry.SetDuration(Clamped(span)));
        _ = policy.FailSafeMax.Iter(span => entry.SetFailSafe(isEnabled: true, maxDuration: Clamped(span)));
        _ = policy.Jitter.Iter(span => entry.SetJittering(Clamped(span)));
        return policy.EagerRefresh.Fold(entry, static (held, ratio) => held.SetEagerRefresh(ratio));
    }

    internal static string Scoped(Option<string> region, string name) => $"{region.Map(Uri.EscapeDataString).IfNone("")}:{name}";

    internal static TimeSpan Clamped(NodaTime.Duration span) => span >= s_maxSpan ? TimeSpan.MaxValue : span.ToTimeSpan();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class CacheLocker(AsyncLazy<ValkeyConnection> connection) : IFusionCacheDistributedLocker {
    public object? AcquireLock(string cacheName, string cacheInstanceId, string operationId, string key, string lockName, TimeSpan timeout, ILogger? logger,
        CancellationToken token)
        => new RedisDistributedLock(lockName, connection.GetValue(token).Multiplexer.GetDatabase()).TryAcquire(timeout, token);

    public async ValueTask<object?> AcquireLockAsync(string cacheName, string cacheInstanceId, string operationId, string key, string lockName, TimeSpan timeout, ILogger? logger,
        CancellationToken token)
        => await new RedisDistributedLock(lockName, (await connection.GetValueAsync(token).ConfigureAwait(false)).Multiplexer.GetDatabase())
            .TryAcquireAsync(timeout, token).ConfigureAwait(false);

    public void ReleaseLock(string cacheName, string cacheInstanceId, string operationId, string key, string lockName, object? lockObj, ILogger? logger,
        CancellationToken token)
        => ((RedisDistributedLockHandle?)lockObj)?.Dispose();

    public ValueTask ReleaseLockAsync(string cacheName, string cacheInstanceId, string operationId, string key, string lockName, object? lockObj, ILogger? logger,
        CancellationToken token)
        => ((RedisDistributedLockHandle?)lockObj)?.DisposeAsync() ?? ValueTask.CompletedTask;
}

internal sealed class MetadataMarshaler : IMarshaler<FusionCacheEntryMetadata, (bool Stale, long? Eager, string? ETag, long? Modified, long? Size, byte? Priority)?> {
    public (bool Stale, long? Eager, string? ETag, long? Modified, long? Size, byte? Priority)? Marshal(FusionCacheEntryMetadata? value)
        => value is null ? null : (value.IsStale, value.EagerExpirationTimestamp, value.ETag, value.LastModifiedTimestamp, value.Size, value.Priority);

    public FusionCacheEntryMetadata? Unmarshal((bool Stale, long? Eager, string? ETag, long? Modified, long? Size, byte? Priority)? value)
        => value is { } entry ? new(entry.Stale, entry.Eager, entry.ETag, entry.Modified, entry.Size, entry.Priority) : null;
}

[GenerateShapeFor<FusionCacheDistributedEntry<EncodedBytes>>]
[GenerateShapeFor<FusionCacheDistributedEntry<long>>]
internal sealed partial class FusionCacheSerializer(FusionCacheSystemTextJsonSerializer fallback) : IFusionCacheSerializer {
    private static readonly MessagePackSerializer s_serializer = new() { SerializeDefaultValues = SerializeDefaultValuesPolicy.Required };

    private static ITypeShape<T>? Shape<T>() => (ITypeShape<T>?)GeneratedTypeShapeProvider.GetTypeShape(typeof(T));

    public byte[] Serialize<T>(T? obj) => Shape<T>() is { } shape ? s_serializer.Serialize(in obj, shape, CancellationToken.None) : fallback.Serialize(obj);

    public T? Deserialize<T>(byte[] data) => Shape<T>() is { } shape ? s_serializer.Deserialize(data, shape, CancellationToken.None) : fallback.Deserialize<T>(data);

    public ValueTask<byte[]> SerializeAsync<T>(T? obj, CancellationToken token = default)
        => Shape<T>() is { } shape ? new(s_serializer.Serialize(in obj, shape, token)) : fallback.SerializeAsync(obj, token);

    public ValueTask<T?> DeserializeAsync<T>(byte[] data, CancellationToken token = default)
        => Shape<T>() is { } shape ? new(s_serializer.Deserialize(data, shape, token)) : fallback.DeserializeAsync<T>(data, token);
}
