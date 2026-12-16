using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Caching.StackExchangeRedis;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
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

public sealed record TieredCacheAddress(string Name, Option<(string Configuration, string KeyPrefix)> Distributed = default, Option<CacheEntryPolicy> DefaultPolicy = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    internal Option<TieredCache> Shared { get; init; }

    internal Option<(StackExchangeRedisInstrumentation Tracing, ILoggerFactory Loggers)> Telemetry { get; init; }

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Shared.Match(
            Some: held => IO.pure<StoreInterpreter>(new TieredCacheInterpreter(now, this, held.Cache, None)),
            None: () => IO.lift(() => TieredCache.Of(this))
                .Map(StoreInterpreter (built) => new TieredCacheInterpreter(now, this, built.Cache, built))
                .MapFail(ValkeyInterpreter.Faulted));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record TieredCache(IFusionCache Cache, Option<AsyncLazy<ValkeyConnection>> Connection) : IAsyncDisposable {
    internal static TieredCache Of(TieredCacheAddress address) {
        ILoggerFactory loggers = address.Telemetry.Map(static held => held.Loggers).IfNone(NullLoggerFactory.Instance);
        Option<AsyncLazy<ValkeyConnection>> connection = address.Distributed
            .Map(static held => ConfigurationOptions
                .Parse(held.Configuration)
                .Apply(static options => (options.AbortOnConnectFail, options.BacklogPolicy) = (false, BacklogPolicy.FailFast)))
            .Map(options => new AsyncLazy<ValkeyConnection>(() => ValkeyConnection.Open(options, address.Telemetry).RunAsync().AsTask(), joinableTaskFactory: null));
        return new TieredCache(
            connection
                .Map(static Func<Task<IConnectionMultiplexer>> (held) => async () => (await held.GetValueAsync().ConfigureAwait(false)).Multiplexer)
                .Fold<IFusionCache>(
                    new FusionCache(
                        new FusionCacheOptions {
                            CacheName = address.Name,
                            CacheKeyPrefix = address.Distributed.Map(static held => held.KeyPrefix).ValueUnsafe(),
                            BackplaneChannelPrefix = address.Distributed.Map(held => held.KeyPrefix + address.Name).ValueUnsafe(),
                            DistributedCacheKeyModifierMode = CacheKeyModifierMode.Suffix,
                            DefaultEntryOptions = address.DefaultPolicy.Fold(new FusionCacheEntryOptions(), Entry),
                        },
                        logger: loggers.CreateLogger<FusionCache>()),
                    (cache, multiplexer) => cache
                        .SetupDistributedCache(
                            new RedisCache(new RedisCacheOptions { ConnectionMultiplexerFactory = multiplexer }),
                            new FusionCacheSystemTextJsonSerializer(new JsonSerializerOptions(address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions())) {
                                TypeInfoResolverChain = { new DefaultJsonTypeInfoResolver() },
                            }))
                        .SetupBackplane(new RedisBackplane(new RedisBackplaneOptions { ConnectionMultiplexerFactory = multiplexer }, loggers.CreateLogger<RedisBackplane>()))
                        .SetupDistributedLocker(new RedisDistributedLocker(
                            new RedisDistributedLockerOptions { ConnectionMultiplexerFactory = multiplexer },
                            loggers.CreateLogger<RedisDistributedLocker>()))),
            connection);
    }

    internal static FusionCacheEntryOptions Entry(FusionCacheEntryOptions defaults, CacheEntryPolicy policy)
        => policy.SoftTimeout.Fold(
            policy.FailSafeMax.Fold(
                policy.Duration.Fold(defaults.Duplicate(), static (entry, span) => entry.SetDuration(span.ToTimeSpan())),
                static (entry, span) => entry.SetFailSafe(true, span.ToTimeSpan())),
            static (entry, span) => entry.SetFactoryTimeouts(span.ToTimeSpan(), keepTimedOutFactoryResult: true));

    public ValueTask DisposeAsync()
        => new(IO.lift(Cache.Dispose).Bind(_ => Connection.Traverse(static held => IO.liftAsync(() => held.DisposeValueAsync().ToUnit())).As()).RunAsync().AsTask());
}

file sealed class TieredCacheInterpreter(IO<Instant> now, TieredCacheAddress address, IFusionCache cache, Option<TieredCache> owned) : StoreInterpreter(now) {
    public override ValueTask DisposeAsync() => owned.Match(Some: static held => held.DisposeAsync(), None: base.DisposeAsync);

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => Fault.Unless(!cache.HasDistributedCache || codec is StoreCodec<TValue>.Json, DataReason.Unsupported, (Engine: GetType(), Region: region, Codec: codec.Kind))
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
