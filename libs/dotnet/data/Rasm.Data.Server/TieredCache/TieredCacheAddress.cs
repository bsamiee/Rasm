using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Caching.StackExchangeRedis;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
using Nerdbank.MessagePack;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Server.Valkey;
using StackExchange.Redis;
using ZiggyCreatures.Caching.Fusion;
using ZiggyCreatures.Caching.Fusion.Backplane.StackExchangeRedis;
using ZiggyCreatures.Caching.Fusion.Internals.Distributed;
using ZiggyCreatures.Caching.Fusion.Locking.Distributed.Redis;
using ZiggyCreatures.Caching.Fusion.Serialization;
using ZiggyCreatures.Caching.Fusion.Serialization.SystemTextJson;

namespace Rasm.Data.Server.TieredCache;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TieredCacheAddress(
    string Name,
    Option<(string Configuration, string KeyPrefix)> Distributed = default,
    Option<string> Backplane = default,
    Option<CacheEntryPolicy> DefaultPolicy = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    internal Option<CacheTiers> Shared { get; init; }

    internal Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Shared.Match(
            Some: held => IO.pure<StoreInterpreter>(new TieredCacheInterpreter(now, held)),
            None: () => IO.lift(() => CacheTiers.Create(this)
                    .Map<StoreInterpreter>(built => new TieredCacheInterpreter(now, built, Some<Func<ValueTask>>(built.DisposeAsync))))
                .MapFail(ValkeyConnection.Faulted));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CacheTiers : System.IAsyncDisposable {
    private static readonly NodaTime.Duration s_maxSpan = NodaTime.Duration.FromTimeSpan(TimeSpan.MaxValue);

    private readonly FusionCache _cache;
    private readonly HashMap<string, AsyncLazy<ValkeyConnection>> _connections;

    private CacheTiers(TieredCacheAddress address, Option<ValkeyConnection> valkey) {
        ILoggerFactory loggers = address.Telemetry.Map(static held => held.Loggers).IfNone(NullLoggerFactory.Instance);
        Option<string> prefix = address.Distributed.Bind(static held => Optional(held.KeyPrefix)).Filter(static key => key.Length > 0);
        FusionCacheOptions options = new() {
            CacheName = address.Name,
            BackplaneChannelPrefix = prefix.Match(Some: key => Scoped(key, address.Name), None: () => $":{address.Name}"),
            DistributedCacheKeyModifierMode = CacheKeyModifierMode.Suffix,
            ReThrowOriginalExceptions = valkey.IsSome,
        };
        _ = prefix.Iter(key => options.CacheKeyPrefix = key);
        Valkey = valkey;
        DefaultPolicy = address.DefaultPolicy;
        options.DefaultEntryOptions = DefaultPolicy.Fold(options.DefaultEntryOptions.SetDurationInfinite(), Entry);
        _ = options.TagsDefaultEntryOptions.SetDurationInfinite().SetDistributedCacheDurationInfinite().SetFailSafe(isEnabled: true, maxDuration: TimeSpan.MaxValue);
        _ = valkey.Iter(_ => {
            options.DefaultEntryOptions.SetSkipMemoryCache();
            (options.DefaultEntryOptions.ReThrowDistributedCacheExceptions, options.DefaultEntryOptions.ReThrowSerializationExceptions) = (true, true);
            (options.TagsDefaultEntryOptions.ReThrowDistributedCacheExceptions, options.TagsDefaultEntryOptions.ReThrowSerializationExceptions) = (true, true);
        });
        _cache = new FusionCache(options, logger: loggers.CreateLogger<FusionCache>());
        _connections = valkey.IsSome
            ? HashMap<string, AsyncLazy<ValkeyConnection>>()
            : toHashMap((address.Distributed.Map(static held => held.Configuration).ToSeq() + address.Backplane.ToSeq()).Distinct().Map(configuration => (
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
            Func<Task<IConnectionMultiplexer>> connect = Connected(held.Configuration);
            IFusionCacheSerializer serializer = valkey.IsSome
                ? new FusionCacheMsgPackSerializer()
                : new FusionCacheSystemTextJsonSerializer(new JsonSerializerOptions(address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions())) {
                    TypeInfoResolverChain = { new DefaultJsonTypeInfoResolver() },
                });
            _ = _cache
                .SetupDistributedCache(new RedisCache(new RedisCacheOptions { ConnectionMultiplexerFactory = connect }), serializer)
                .SetupDistributedLocker(new RedisDistributedLocker(
                    new RedisDistributedLockerOptions { ConnectionMultiplexerFactory = connect },
                    loggers.CreateLogger<RedisDistributedLocker>()));
        });
        _ = address.Backplane.Iter(configuration => _cache.SetupBackplane(new RedisBackplane(
            new RedisBackplaneOptions { ConnectionMultiplexerFactory = Connected(configuration) },
            loggers.CreateLogger<RedisBackplane>())));
    }

    internal IFusionCache Cache => _cache;

    internal Option<ValkeyConnection> Valkey { get; }

    internal Option<CacheEntryPolicy> DefaultPolicy { get; }

    internal static Fin<CacheTiers> Create(TieredCacheAddress address, Option<ValkeyConnection> valkey = default)
        => address.DefaultPolicy.Traverse(static policy => policy.Validated()).As().Map(_ => new CacheTiers(address, valkey));

    public async ValueTask DisposeAsync() {
        _cache.Dispose();
        await Task.WhenAll(toSeq(_connections.Values).Map(static held => held.DisposeValueAsync())).ConfigureAwait(false);
        await Valkey.Match(Some: static held => held.DisposeAsync(), None: static () => ValueTask.CompletedTask).ConfigureAwait(false);
    }

    internal static FusionCacheEntryOptions Entry(FusionCacheEntryOptions defaults, CacheEntryPolicy policy) {
        FusionCacheEntryOptions entry = defaults.Duplicate().SetFactoryTimeouts(policy.SoftTimeout.Map(Clamped).ToNullable(), policy.HardTimeout.Map(Clamped).ToNullable());
        _ = policy.Expiry.Iter(span => entry.SetDuration(Clamped(span)));
        _ = policy.FailSafeMax.Iter(span => entry.SetFailSafe(isEnabled: true, maxDuration: Clamped(span)));
        _ = policy.Jitter.Iter(span => entry.SetJittering(Clamped(span)));
        return policy.EagerRefresh.Fold(entry, static (held, ratio) => held.SetEagerRefresh(ratio));
    }

    internal static string Scoped(string region, string name) => string.Join(':', Uri.EscapeDataString(region), name);

    internal static TimeSpan Clamped(NodaTime.Duration span) => span >= s_maxSpan ? TimeSpan.MaxValue : span.ToTimeSpan();

    private Func<Task<IConnectionMultiplexer>> Connected(string configuration)
        => Valkey.Match<Func<Task<IConnectionMultiplexer>>>(
            Some: static connection => () => Task.FromResult<IConnectionMultiplexer>(connection.Multiplexer),
            None: () => async () => (await _connections[configuration].GetValueAsync(CancellationToken.None).ConfigureAwait(false)).Multiplexer);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[GenerateShapeFor<FusionCacheDistributedEntry<EncodedBytes>>]
[GenerateShapeFor<FusionCacheDistributedEntry<long>>]
internal sealed partial class CacheEntryShapes;

file sealed class FusionCacheMsgPackSerializer : IFusionCacheSerializer {
    private static readonly MessagePackSerializer s_serializer = StoreCodec.MessagePack(
        CacheEntryShapes.GeneratedTypeShapeProvider.GetTypeShapeOrThrow<FusionCacheDistributedEntry<EncodedBytes>>()) with {
        SerializeDefaultValues = SerializeDefaultValuesPolicy.Required,
    };

    public byte[] Serialize<T>(T? obj)
        => s_serializer.Serialize(in obj, CacheEntryShapes.GeneratedTypeShapeProvider.GetTypeShapeOrThrow<T>(), s_serializer.StartingContext.CancellationToken);

    public T? Deserialize<T>(byte[] data)
        => s_serializer.Deserialize(data, CacheEntryShapes.GeneratedTypeShapeProvider.GetTypeShapeOrThrow<T>(), s_serializer.StartingContext.CancellationToken);

    public ValueTask<byte[]> SerializeAsync<T>(T? obj, CancellationToken token = default)
        => new(s_serializer.Serialize(in obj, CacheEntryShapes.GeneratedTypeShapeProvider.GetTypeShapeOrThrow<T>(), token));

    public ValueTask<T?> DeserializeAsync<T>(byte[] data, CancellationToken token = default)
        => new(s_serializer.Deserialize(data, CacheEntryShapes.GeneratedTypeShapeProvider.GetTypeShapeOrThrow<T>(), token));
}
