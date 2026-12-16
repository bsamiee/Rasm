using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Caching.StackExchangeRedis;
using NodaTime;
using OpenTelemetry.Instrumentation.StackExchangeRedis;
using Rasm.Data.Documents;
using StackExchange.Redis;
using ZiggyCreatures.Caching.Fusion;
using ZiggyCreatures.Caching.Fusion.Backplane.StackExchangeRedis;
using ZiggyCreatures.Caching.Fusion.Locking.Distributed.Redis;
using ZiggyCreatures.Caching.Fusion.Plugins;
using ZiggyCreatures.Caching.Fusion.Serialization.SystemTextJson;

namespace Rasm.Data.Server.Caching;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TieredCacheAddress(string Name, Option<(string Configuration, string KeyPrefix)> Distributed = default, Option<CacheEntryPolicy> DefaultPolicy = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    internal Option<IFusionCache> Cache { get; init; }

    internal Option<StackExchangeRedisInstrumentation> Instrumentation { get; init; }

    internal static FusionCacheEntryOptions Entry(CacheEntryPolicy policy, FusionCacheEntryOptions defaults)
        => policy.SoftTimeout.Fold(
            policy.FailSafeMax.Fold(
                policy.Duration.Fold(defaults.Duplicate(), static (entry, span) => entry.SetDuration(span.ToTimeSpan())),
                static (entry, span) => entry.SetFailSafe(true, span.ToTimeSpan())),
            static (entry, span) => entry.SetFactoryTimeouts(span.ToTimeSpan(), keepTimedOutFactoryResult: true));

    internal IFusionCache Build()
        => Distributed.Fold(
            new FusionCache(new FusionCacheOptions {
                CacheName = Name,
                CacheKeyPrefix = Distributed.Map(static held => held.KeyPrefix).ValueUnsafe(),
                DefaultEntryOptions = DefaultPolicy.Map(static policy => Entry(policy, new FusionCacheEntryOptions())).IfNone(static () => new FusionCacheEntryOptions()),
            }),
            (cache, distributed) => fun(cache.AddPlugin)(new DistributedTier(
                    distributed.Configuration,
                    Name,
                    Instrumentation,
                    new JsonSerializerOptions(JsonOptions.IfNone(static () => StoreCodec.JsonOptions())) { TypeInfoResolverChain = { new DefaultJsonTypeInfoResolver() } }))
                .Return(cache));

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => IO.lift(StoreInterpreter () => new TieredCacheInterpreter(now, this, Cache.IfNone(Build)));
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class DistributedTier(string configuration, string name, Option<StackExchangeRedisInstrumentation> instrumentation, JsonSerializerOptions json)
    : IFusionCachePlugin {
    private readonly Lazy<Task<(ConnectionMultiplexer Connection, Option<IDisposable> Traced)>> _opened = new(() => IO
        .liftAsync(() => ConnectionMultiplexer.ConnectAsync(configuration))
        .Bind(connection => IO.lift(() => (Connection: connection, Traced: instrumentation.Map(held => held.AddConnection(name, connection)))))
        .RunAsync()
        .AsTask());

    private Func<Task<IConnectionMultiplexer>> Factory => async () => (await _opened.Value.ConfigureAwait(false)).Connection;

    public void Start(IFusionCache cache)
        => cache
            .SetupDistributedCache(new RedisCache(new RedisCacheOptions { ConnectionMultiplexerFactory = Factory }), new FusionCacheSystemTextJsonSerializer(json))
            .SetupBackplane(new RedisBackplane(new RedisBackplaneOptions { ConnectionMultiplexerFactory = Factory }))
            .SetupDistributedLocker(new RedisDistributedLocker(new RedisDistributedLockerOptions { ConnectionMultiplexerFactory = Factory }));

    public void Stop(IFusionCache cache)
        => ignore(_opened.IsValueCreated
            ? _opened.Value.ContinueWith(
                static opened => opened.Result.Traced.Iter(static held => held.Dispose()).Return(() => fun(opened.Result.Connection.Dispose)()),
                CancellationToken.None,
                TaskContinuationOptions.OnlyOnRanToCompletion,
                TaskScheduler.Default)
            : Task.CompletedTask);
}

file sealed class TieredCacheInterpreter(IO<Instant> now, TieredCacheAddress address, IFusionCache cache) : StoreInterpreter(now) {
    public override ValueTask DisposeAsync() => address.Cache.Map(static _ => unit).IfNone(() => fun(cache.Dispose)()).Return(base.DisposeAsync);

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => Fault.Unless(!cache.HasDistributedCache || codec is StoreCodec<TValue>.Json, DataReason.Unsupported, (Engine: GetType(), Region: region, Codec: codec.Kind))
            .Map(_ => IO
                .liftVAsync(env => cache.GetOrSetAsync<TValue>(
                    $"{region}:{key}",
                    (_, token) => factory().RunAsync(token).AsTask(),
                    options: policy.Map(held => TieredCacheAddress.Entry(held, cache.DefaultEntryOptions)).ValueUnsafe(),
                    tags: policy.ToSeq().Bind(static held => held.Tags).Map(tag => $"{region}:{tag}"),
                    token: env.Token))
                .Map(static value => IO.pure(value)));

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key)
        => IO.liftVAsync(env => cache.RemoveAsync($"{region}:{key}", token: env.Token).ToUnit()).Map(static done => IO.pure(done));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => IO.liftVAsync(env => cache.RemoveByTagAsync($"{region}:{tag}", token: env.Token).ToUnit()).Map(static done => IO.pure(done));
}
