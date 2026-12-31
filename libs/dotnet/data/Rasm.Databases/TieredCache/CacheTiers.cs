using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Medallion.Threading.Redis;
using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Caching.StackExchangeRedis;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Nerdbank.MessagePack;
using Rasm.Databases.Valkey;
using Rasm.Storage.Caching;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using StackExchange.Redis;
using ZiggyCreatures.Caching.Fusion;
using ZiggyCreatures.Caching.Fusion.Backplane.StackExchangeRedis;
using ZiggyCreatures.Caching.Fusion.Internals;
using ZiggyCreatures.Caching.Fusion.Internals.Distributed;
using ZiggyCreatures.Caching.Fusion.Locking.Distributed;
using ZiggyCreatures.Caching.Fusion.MicrosoftHybridCache;
using ZiggyCreatures.Caching.Fusion.Serialization;
using ZiggyCreatures.Caching.Fusion.Serialization.SystemTextJson;

[assembly: TypeShapeExtension(typeof(FusionCacheEntryMetadata), Marshaler = typeof(Rasm.Databases.TieredCache.MetadataMarshaler))]

namespace Rasm.Databases.TieredCache;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CacheTiers(
    FusionCache cache,
    TieredCacheAddress address,
    Option<ValkeyConnection> valkey,
    IO<Unit> close) : IAsyncDisposable {
    private static readonly NodaTime.Duration s_maxSpan = NodaTime.Duration.FromTimeSpan(TimeSpan.MaxValue);

    private readonly FrozenDictionary<(string Region, Type ValueType), RegisteredCodec> _registered =
        address.Codecs.ToFrozenDictionary(static codec => (codec.Region, codec.ValueType));

    private readonly FrozenDictionary<string, ImmutableArray<string>> _regionCodecIds =
        address.Codecs.AsEnumerable().GroupBy(static codec => codec.Region, StringComparer.Ordinal)
            .ToFrozenDictionary(static group => group.Key, static group => group.Select(static codec => codec.Identity).ToImmutableArray(), StringComparer.Ordinal);

    private int _disposed;

    internal FusionCache Cache { get; } = cache;
    internal HybridCache Hybrid { get; } = new FusionHybridCache(cache);
    internal Option<ValkeyConnection> Valkey { get; } = valkey;
    internal Option<CacheEntryPolicy> DefaultPolicy { get; } = address.DefaultPolicy;
    internal FusionCacheEntryOptions FreshLookupOptions { get; } = cache.DefaultEntryOptions.Duplicate().SetAllowStaleOnReadOnly(allowStale: false);
    internal FusionCacheEntryOptions StaleLookupOptions { get; } = cache.DefaultEntryOptions.Duplicate().SetAllowStaleOnReadOnly(allowStale: true);

    // --- [LIFECYCLE]

    internal static IO<CacheTiers> Open(TieredCacheAddress address, Option<ValkeyConnection> valkey = default)
        => IO.lift(address.Validated().Bind(valid => Fault.Unless(
                valkey.IsNone || !valid.DefaultPolicy.Exists(static policy => policy.Size.IsSome),
                StorageReason.Unsupported, (valid.Name, Policy: valid.DefaultPolicy)).Map(_ => valid)))
            .Bind(valid => IO.lift(static () => Atom(unitIO)).Using(release => Connected(valid, valkey, release),
                static (release, result) => when(result.IsFail, release.Value)));

    private static IO<CacheTiers> Connected(TieredCacheAddress address, Option<ValkeyConnection> valkey, Atom<IO<Unit>> release) {
        Option<string> distributed = address.Distributed.Map(static entry => entry.Configuration);
        Option<string> backplane = address.Invalidation;
        ILoggerFactory loggerFactory = address.Loggers.IfNone(NullLoggerFactory.Instance);
        Seq<string> settings = valkey.IsSome ? [] : toSeq((distributed.ToSeq() + backplane.ToSeq()).Distinct(StringComparer.Ordinal)).Strict();
        return settings.MapM(Connect).Map(Built);

        IO<(string Configuration, ValkeyConnection Connection)> Connect(string configuration)
            => ValkeyConnection.Open(configuration, Some(Configure), address.Loggers, address.Tracing)
                .Transferring(connection => IO.lift(() => (configuration, Own(connection, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit())))));

        void Configure(ConfigurationOptions parsed) {
            parsed.AbortOnConnectFail = false;
            parsed.BacklogPolicy = BacklogPolicy.FailFast;
            _ = address.ConfigureConnection.Iter(apply => apply(parsed));
        }

        TA Own<TA>(TA resource, Func<TA, IO<Unit>> dispose) {
            IO<Unit> stop = dispose(resource);
            _ = release.Swap(rest => stop.Ensuring(rest));
            return resource;
        }

        TA OwnDisposable<TA>(TA resource) where TA : IDisposable => Own(resource, static held => IO.lift(held.Dispose));

        CacheTiers Built(Seq<(string Configuration, ValkeyConnection Connection)> connections) {
            HashMap<string, ValkeyConnection> mapped = toHashMap(connections);
            ValkeyConnection Connection(string key) => valkey.IfNone(() => mapped[key]);
            Option<string> prefix = address.Distributed.Map(static held => held.KeyPrefix).Filter(static key => key.Length > 0);
            string scope = Scoped(prefix, Scoped(address.Name, valkey.IsSome ? CodecKind.MsgPack.Key : CodecKind.Json.Key));
            MemoryCache? memory = (valkey.IsSome ? None : address.MemorySizeLimit)
                .Map(limit => OwnDisposable(new MemoryCache(new MemoryCacheOptions { SizeLimit = limit }))).ValueUnsafe();
            Option<(string Configuration, RedisCache Cache)> redis = distributed
                .Map(configuration => (configuration, OwnDisposable(new RedisCache(new RedisCacheOptions {
                    ConnectionMultiplexerFactory = () => CacheConnectionAsync(configuration),
                }))));
            FusionCacheOptions options = new() {
                CacheName = address.Name,
                CacheKeyPrefix = $"{scope}:",
                BackplaneChannelPrefix = scope,
                WaitForInitialBackplaneSubscribe = backplane.IsSome,
                DistributedCacheKeyModifierMode = CacheKeyModifierMode.Suffix,
                ReThrowOriginalExceptions = valkey.IsSome,
            };
            _ = options.DefaultEntryOptions.SetDurationInfinite();
            _ = options.TagsDefaultEntryOptions.SetDurationInfinite().SetDistributedCacheDurationInfinite().SetFailSafe(isEnabled: true, maxDuration: TimeSpan.MaxValue);
            _ = Seq(options.DefaultEntryOptions, options.TagsDefaultEntryOptions).Iter(entry => {
                _ = Optional(memory).Iter(_ => entry.SetSize(1L));
                _ = valkey.Iter(_ => (entry.SetSkipMemoryCache().ReThrowDistributedCacheExceptions, entry.ReThrowSerializationExceptions) = (true, true));
            });
            options.DefaultEntryOptions = address.DefaultPolicy.Fold(options.DefaultEntryOptions, Entry);
            FusionCache cache = OwnDisposable(new FusionCache(options, memoryCache: memory, logger: loggerFactory.CreateLogger<FusionCache>()));
            _ = redis.Iter(held => {
                FusionCacheSystemTextJsonSerializer json = new(new JsonSerializerOptions(address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions())) {
                    TypeInfoResolverChain = { new DefaultJsonTypeInfoResolver() },
                });
                _ = cache.SetupDistributedCache(held.Cache, new FusionCacheSerializer(json, valkey.IsSome))
                    .SetupDistributedLocker(new CacheLocker(Connection(held.Configuration)));
            });
            _ = backplane.Iter(configuration => {
                ValkeyConnection connection = Connection(configuration);
                _ = cache.SetupBackplane(new RedisBackplane(
                    new RedisBackplaneOptions { ConnectionMultiplexerFactory = () => Task.FromResult<IConnectionMultiplexer>(connection.Multiplexer) },
                    loggerFactory.CreateLogger<RedisBackplane>()));
            });

            return new CacheTiers(cache, address, valkey, release.ValueIO.Bind(identity)
                .Ensuring(valkey.Match(Some: static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()), None: static () => unitIO)));
        }

        async Task<IConnectionMultiplexer> CacheConnectionAsync(string configuration) {
            ConfigurationOptions parsed = valkey.Match(Some: static held => held.ConnectionOptions, None: () => Parse(configuration));
            parsed.LoggerFactory ??= loggerFactory;
            ConnectionMultiplexer connection = await ConnectionMultiplexer.ConnectAsync(parsed).ConfigureAwait(false);
            try {
                _ = address.Tracing.Iter(instrumentation => OwnDisposable(instrumentation.AddConnection(connection)));
                return connection;
            } catch {
                await connection.DisposeAsync().ConfigureAwait(false);
                throw;
            }
        }

        ConfigurationOptions Parse(string configuration) {
            ConfigurationOptions parsed = ConfigurationOptions.Parse(configuration);
            Configure(parsed);
            return parsed;
        }
    }

    // --- [CODECS]

    internal Option<RegisteredCodec<TValue>> FindCodec<TValue>(string region)
        => _registered.TryGetValue((region, typeof(TValue)), out RegisteredCodec? held) && held is RegisteredCodec<TValue> typed
            ? Some(typed)
            : None;

    internal bool AcceptsUnregistered(CodecKind kind) => !Cache.HasDistributedCache || kind == CodecKind.Json || address.AllowAdHocCodecs;

    // --- [KEYS]

    internal Seq<string> KeysForRemoval(string region, string key)
        => Seq(Scoped(region, key))
            + (_regionCodecIds.TryGetValue(region, out ImmutableArray<string> registrations)
                ? toSeq(registrations).Map(codecId => RegisteredKey(region, codecId, key))
                : [])
            + (Valkey.IsNone
                ? toSeq(CodecKind.Items).Filter(AcceptsUnregistered).Map(kind => AdHocKey(region, kind, key))
                : []);

    internal static string Scoped(Option<string> region, string name) => $"{region.Map(Uri.EscapeDataString).IfNone("")}:{name}";

    internal static string Unscope(string region, string tag) {
        string prefix = $"{Uri.EscapeDataString(region)}:";
        return tag.StartsWith(prefix, StringComparison.Ordinal) ? tag[prefix.Length..] : tag;
    }

    internal static string RegisteredKey(string region, string codecId, string key)
        => $"{nameof(RegisteredCodec)}:{Uri.EscapeDataString(region)}:{Uri.EscapeDataString(codecId)}:{key}";

    internal static string AdHocKey(string region, CodecKind kind, string key)
        => $"v2:raw:{Uri.EscapeDataString(region)}:{Uri.EscapeDataString(kind.Key)}:{key}";

    // --- [POLICIES]

    internal static Fin<Option<CacheEntryPolicy>> MergePolicy(Option<CacheEntryPolicy> defaults, Option<CacheEntryPolicy> current, bool allowSize) {
        Option<CacheEntryPolicy> policy = defaults.Bind(left => current.Map(right => Combine(left, right))) || current || defaults;
        return Fault.Unless(allowSize || !policy.Exists(static entry => entry.Size.IsSome),
                StorageReason.Unsupported, (Policy: policy, Reason: "memory size requires an enabled memory cache"))
            .Bind(_ => policy.Traverse(static entry => entry.Validated()).As());

        static CacheEntryPolicy Combine(CacheEntryPolicy left, CacheEntryPolicy right)
            => new(
                Expiry: right.Expiry || left.Expiry,
                FailSafeMax: right.FailSafeMax || left.FailSafeMax,
                SoftTimeout: right.SoftTimeout || left.SoftTimeout,
                Tags: toSeq((right.Tags + left.Tags).Distinct(StringComparer.Ordinal)).Strict(),
                HardTimeout: right.HardTimeout || left.HardTimeout,
                Jitter: right.Jitter || left.Jitter,
                EagerRefresh: right.EagerRefresh || left.EagerRefresh) {
                FailSafeThrottle = right.FailSafeThrottle || left.FailSafeThrottle,
                Size = right.Size || left.Size,
            };
    }

    internal static FusionCacheEntryOptions Entry(FusionCacheEntryOptions defaults, CacheEntryPolicy policy) {
        FusionCacheEntryOptions entry = defaults.Duplicate();
        ApplyPolicy(entry, policy);
        return entry;
    }

    internal static void ApplyPolicy(FusionCacheEntryOptions target, CacheEntryPolicy policy) {
        if (policy.SoftTimeout.IsSome || policy.HardTimeout.IsSome) {
            _ = target.SetFactoryTimeouts(
                policy.SoftTimeout.Map(Clamped).ToNullable(),
                policy.HardTimeout.Map(Clamped).ToNullable());
        }

        _ = policy.Expiry.Iter(span => target.SetDuration(Clamped(span)));
        if (policy.FailSafeMax.IsSome || policy.FailSafeThrottle.IsSome) {
            _ = target.SetFailSafe(
                isEnabled: true,
                maxDuration: policy.FailSafeMax.Map(Clamped).ToNullable(),
                throttleDuration: policy.FailSafeThrottle.Map(Clamped).ToNullable());
        }

        _ = policy.Jitter.Iter(span => target.SetJittering(Clamped(span)));
        _ = policy.EagerRefresh.Iter(ratio => target.SetEagerRefresh(ratio));
        _ = policy.Size.Iter(size => target.SetSize(size));
    }

    internal static TimeSpan Clamped(NodaTime.Duration span) => span >= s_maxSpan ? TimeSpan.MaxValue : span.ToTimeSpan();

    // --- [CLEANUP]

    public ValueTask DisposeAsync()
        => Interlocked.Exchange(ref _disposed, 1) is 0
            ? new(close.RunAsync(CancellationToken.None).AsTask())
            : ValueTask.CompletedTask;
}

internal sealed class CacheLocker(ValkeyConnection connection) : IFusionCacheDistributedLocker {
    public object? AcquireLock(string cacheName, string cacheInstanceId, string operationId, string key, string lockName, TimeSpan timeout, ILogger? logger,
        CancellationToken token)
        => new RedisDistributedLock(lockName, connection.Multiplexer.GetDatabase()).TryAcquire(timeout, token);

    public async ValueTask<object?> AcquireLockAsync(string cacheName, string cacheInstanceId, string operationId, string key, string lockName, TimeSpan timeout, ILogger? logger,
        CancellationToken token)
        => await new RedisDistributedLock(lockName, connection.Multiplexer.GetDatabase())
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
internal sealed partial class FusionCacheSerializer(
    FusionCacheSystemTextJsonSerializer fallback,
    bool binaryTags) : IFusionCacheSerializer {
    private static readonly MessagePackSerializer s_serializer = new() { SerializeDefaultValues = SerializeDefaultValuesPolicy.Required };

    public byte[] Serialize<T>(T? obj)
        => Shape<T>() is { } shape ? s_serializer.Serialize(in obj, shape, CancellationToken.None) : fallback.Serialize(obj);

    public T? Deserialize<T>(byte[] data)
        => Shape<T>() is { } shape ? s_serializer.Deserialize(data, shape, CancellationToken.None) : fallback.Deserialize<T>(data);

    public ValueTask<byte[]> SerializeAsync<T>(T? obj, CancellationToken token = default)
        => Shape<T>() is { } shape ? new(s_serializer.Serialize(in obj, shape, token)) : fallback.SerializeAsync(obj, token);

    public ValueTask<T?> DeserializeAsync<T>(byte[] data, CancellationToken token = default)
        => Shape<T>() is { } shape ? new(s_serializer.Deserialize(data, shape, token)) : fallback.DeserializeAsync<T>(data, token);

    private ITypeShape<T>? Shape<T>()
        => typeof(T) == typeof(FusionCacheDistributedEntry<EncodedBytes>)
            || (binaryTags && typeof(T) == typeof(FusionCacheDistributedEntry<long>))
            ? GeneratedTypeShapeProvider.GetTypeShape<T>()
            : null;
}
