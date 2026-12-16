using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Caching.StackExchangeRedis;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Documents;
using StackExchange.Redis;
using ZiggyCreatures.Caching.Fusion;
using ZiggyCreatures.Caching.Fusion.Backplane.StackExchangeRedis;
using ZiggyCreatures.Caching.Fusion.Locking.Distributed.Redis;
using ZiggyCreatures.Caching.Fusion.Serialization.SystemTextJson;

namespace Rasm.Data.Server.Caching;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TieredCacheAddress(string Name, Option<(string Configuration, string KeyPrefix)> Distributed = default, Option<string> Backplane = default,
    Option<CacheEntryPolicy> DefaultPolicy = default, Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    internal Option<TieredCache> Shared { get; init; }

    internal Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Shared.Match(
            Some: held => IO.pure<StoreInterpreter>(new TieredCacheInterpreter(now, this, held.Cache, None)),
            None: () => IO.lift(() => new TieredCache(this))
                .Map(StoreInterpreter (built) => new TieredCacheInterpreter(now, this, built.Cache, built))
                .MapFail(ValkeyInterpreter.Faulted));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TieredCache : IAsyncDisposable {
    private readonly FusionCache _cache;
    private readonly HashMap<string, Microsoft.VisualStudio.Threading.AsyncLazy<ValkeyConnection>> _connections;

    internal TieredCache(TieredCacheAddress address) {
        ILoggerFactory loggers = address.Telemetry.Map(static held => held.Loggers).IfNone(NullLoggerFactory.Instance);
        _cache = new FusionCache(
            new FusionCacheOptions {
                CacheName = address.Name,
                CacheKeyPrefix = address.Distributed.Map(static held => held.KeyPrefix).ValueUnsafe(),
                BackplaneChannelPrefix = address.Distributed.Map(static held => held.KeyPrefix).IfNone("") + address.Name,
                DistributedCacheKeyModifierMode = CacheKeyModifierMode.Suffix,
                DefaultEntryOptions = address.DefaultPolicy.Fold(new FusionCacheEntryOptions(), Entry),
            },
            logger: loggers.CreateLogger<FusionCache>());
        _connections = toHashMap((address.Distributed.Map(static held => held.Configuration).ToSeq() + address.Backplane.ToSeq()).Distinct().Map(configuration => (
            configuration,
            new Microsoft.VisualStudio.Threading.AsyncLazy<ValkeyConnection>(
                () => ValkeyConnection
                    .Open(
                        ConfigurationOptions.Parse(configuration).Apply(static options => (options.AbortOnConnectFail, options.BacklogPolicy) = (false, BacklogPolicy.FailFast)),
                        address.Telemetry)
                    .RunAsync(CancellationToken.None)
                    .AsTask(),
                joinableTaskFactory: null))));
        _ = address.Distributed.Iter(held => _cache
            .SetupDistributedCache(
                new RedisCache(new RedisCacheOptions { ConnectionMultiplexerFactory = Connected(held.Configuration) }),
                new FusionCacheSystemTextJsonSerializer(new JsonSerializerOptions(address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions())) {
                    TypeInfoResolverChain = { new DefaultJsonTypeInfoResolver() },
                }))
            .SetupDistributedLocker(new RedisDistributedLocker(
                new RedisDistributedLockerOptions { ConnectionMultiplexerFactory = Connected(held.Configuration) },
                loggers.CreateLogger<RedisDistributedLocker>())));
        _ = address.Backplane.Iter(configuration => _cache.SetupBackplane(new RedisBackplane(
            new RedisBackplaneOptions { ConnectionMultiplexerFactory = Connected(configuration) },
            loggers.CreateLogger<RedisBackplane>())));
    }

    internal IFusionCache Cache => _cache;

    public async ValueTask DisposeAsync() {
        _cache.Dispose();
        await Task.WhenAll(toSeq(_connections.Values).Map(static held => held.DisposeValueAsync())).ConfigureAwait(false);
    }

    private Func<Task<IConnectionMultiplexer>> Connected(string configuration)
        => async () => (await _connections[configuration].GetValueAsync(CancellationToken.None).ConfigureAwait(false)).Multiplexer;

    internal static FusionCacheEntryOptions Entry(FusionCacheEntryOptions defaults, CacheEntryPolicy policy)
        => policy.SoftTimeout.Fold(
            policy.FailSafeMax.Fold(
                policy.Duration.Fold(defaults.Duplicate(), static (entry, span) => entry.SetDuration(span.ToTimeSpan())),
                static (entry, span) => entry.SetFailSafe(isEnabled: true, span.ToTimeSpan())),
            static (entry, span) => entry.SetFactoryTimeouts(span.ToTimeSpan(), keepTimedOutFactoryResult: true));
}

file sealed class TieredCacheInterpreter(IO<Instant> now, TieredCacheAddress address, IFusionCache cache, Option<TieredCache> owned) : StoreInterpreter(now) {
    public override async ValueTask DisposeAsync() {
        await owned.Match(Some: static held => held.DisposeAsync(), None: static () => ValueTask.CompletedTask).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => Fault.Unless(!cache.HasDistributedCache || codec is StoreCodec<TValue>.Json, DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Codec: codec.Kind))
            .Map(_ => IO
                .liftVAsync(env => cache.GetOrSetAsync<TValue>(
                    Scoped(region, key),
                    (_, token) => factory().RunAsync(token).AsTask(),
                    options: policy.Fold(cache.DefaultEntryOptions, TieredCache.Entry),
                    tags: (policy.ToSeq() + address.DefaultPolicy.ToSeq()).Bind(static held => held.Tags).Map(tag => Scoped(region, tag)),
                    token: env.Token))
                .Map(static value => IO.pure(value)));

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key)
        => IO.liftVAsync(env => cache.RemoveAsync(Scoped(region, key), token: env.Token).ToUnit()).Map(static done => IO.pure(done));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => IO.liftVAsync(env => cache.RemoveByTagAsync(Scoped(region, tag), token: env.Token).ToUnit()).Map(static done => IO.pure(done));

    private static string Scoped(string region, string name) => string.Join(':', Uri.EscapeDataString(region), name);
}
