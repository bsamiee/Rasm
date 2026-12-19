using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Medallion.Threading.Redis;
using Microsoft.Extensions.Caching.Hybrid;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Caching.StackExchangeRedis;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Nerdbank.MessagePack;
using Rasm.Data.Server.Valkey;
using StackExchange.Redis;
using ZiggyCreatures.Caching.Fusion;
using ZiggyCreatures.Caching.Fusion.Backplane.StackExchangeRedis;
using ZiggyCreatures.Caching.Fusion.Internals;
using ZiggyCreatures.Caching.Fusion.Internals.Distributed;
using ZiggyCreatures.Caching.Fusion.Locking.Distributed;
using ZiggyCreatures.Caching.Fusion.MicrosoftHybridCache;
using ZiggyCreatures.Caching.Fusion.Serialization;
using ZiggyCreatures.Caching.Fusion.Serialization.SystemTextJson;

[assembly: TypeShapeExtension(typeof(FusionCacheEntryMetadata), Marshaler = typeof(Rasm.Data.Server.TieredCache.MetadataMarshaler))]

namespace Rasm.Data.Server.TieredCache;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RegisteredEntry<TValue>(string CodecId, TValue Value);

internal sealed record RegisteredWireEnvelope(
    string CodecId,
    EncodedBytes Payload,
    long Timestamp,
    long LogicalExpirationTimestamp,
    string[]? Tags,
    FusionCacheEntryMetadata? Metadata);

internal interface IRegisteredCodecAdapter {
    RegisteredWireEnvelope Marshal(object entry);

    object Unmarshal(RegisteredWireEnvelope envelope);
}

internal abstract class RegisteredCodec {
    internal abstract string Region { get; }

    internal abstract string Identity { get; }

    internal abstract Type ValueType { get; }

    internal abstract CodecKind Kind { get; }

    internal abstract Type DistributedEntryType { get; }

    internal abstract IRegisteredCodecAdapter CreateAdapter(Seq<RegisteredCodec> group);
}

internal sealed class RegisteredCodec<TValue>(string region, string identity, StoreCodec<TValue> codec) : RegisteredCodec {
    internal override string Region => region;

    internal override string Identity => identity;

    internal override Type ValueType => typeof(TValue);

    internal override CodecKind Kind => codec.Kind;

    internal StoreCodec<TValue> Codec { get; } = codec;

    internal override Type DistributedEntryType => typeof(FusionCacheDistributedEntry<RegisteredEntry<TValue>>);

    internal override IRegisteredCodecAdapter CreateAdapter(Seq<RegisteredCodec> group) {
        Dictionary<string, RegisteredCodec<TValue>> map = new(StringComparer.Ordinal);
        foreach (RegisteredCodec item in group) {
            if (item is RegisteredCodec<TValue> typed)
                map[typed.Identity] = typed;
        }

        return new RegisteredCodecAdapter<TValue>(map.ToFrozenDictionary(StringComparer.Ordinal));
    }
}

internal sealed class RegisteredCodecAdapter<TValue>(FrozenDictionary<string, RegisteredCodec<TValue>> byId) : IRegisteredCodecAdapter {
    public RegisteredWireEnvelope Marshal(object entry) {
        FusionCacheDistributedEntry<RegisteredEntry<TValue>> typed = (FusionCacheDistributedEntry<RegisteredEntry<TValue>>)entry;
        if (!byId.TryGetValue(typed.Value.CodecId, out RegisteredCodec<TValue>? registration))
            throw Fault.Of(DataReason.Unreadable, (CodecId: typed.Value.CodecId, Type: typeof(TValue))).ToException();
        EncodedBytes payload = registration.Codec.Encode(typed.Value.Value).ThrowIfFail();
        return new RegisteredWireEnvelope(typed.Value.CodecId, payload, typed.Timestamp, typed.LogicalExpirationTimestamp, typed.Tags, typed.Metadata);
    }

    public object Unmarshal(RegisteredWireEnvelope envelope) {
        if (!byId.TryGetValue(envelope.CodecId, out RegisteredCodec<TValue>? registration) || registration.Kind != envelope.Payload.Kind)
            throw Fault.Of(DataReason.Unreadable, (CodecId: envelope.CodecId, Kind: envelope.Payload.Kind, Type: typeof(TValue))).ToException();
        TValue value = registration.Codec.Decode(envelope.Payload).ThrowIfFail();
        return new FusionCacheDistributedEntry<RegisteredEntry<TValue>>(
            new RegisteredEntry<TValue>(envelope.CodecId, value),
            envelope.Timestamp,
            envelope.LogicalExpirationTimestamp,
            envelope.Tags,
            envelope.Metadata);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CacheTiers : IAsyncDisposable {

    // --- [LIFECYCLE]

    private static readonly NodaTime.Duration s_maxSpan = NodaTime.Duration.FromTimeSpan(TimeSpan.MaxValue);

    private readonly bool _hasDistributed;
    private readonly MemoryCache? _memory;
    private readonly RedisCache? _distributed;
    private readonly HashMap<string, ValkeyConnection> _connections;
    private readonly FrozenDictionary<(string Region, Type ValueType), RegisteredCodec> _registered;
    private readonly FrozenDictionary<string, ImmutableArray<string>> _regionCodecIds;
    private int _disposed;

    private CacheTiers(TieredCacheAddress address, Option<ValkeyConnection> valkey, HashMap<string, ValkeyConnection> connections, ILoggerFactory loggers) {
        _hasDistributed = address.Distributed.IsSome;
        _connections = connections;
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
        AllowsAdHocCodecs = address.AllowAdHocCodecs;
        _ = options.DefaultEntryOptions.SetDurationInfinite();
        _ = options.TagsDefaultEntryOptions.SetDurationInfinite().SetDistributedCacheDurationInfinite().SetFailSafe(isEnabled: true, maxDuration: TimeSpan.MaxValue);
        MemoryCache? memory = null;
        IFusionCache? cache = null;
        RedisCache? distributed = null;
        try {
            if (valkey.IsNone && address.MemorySizeLimit is { IsSome: true }) {
                long limit = address.MemorySizeLimit.IfNone(TieredCacheAddress.DefaultMemorySizeLimit);
                memory = new MemoryCache(new MemoryCacheOptions { SizeLimit = limit });
                _ = options.DefaultEntryOptions.SetSize(1L);
                _ = options.TagsDefaultEntryOptions.SetSize(1L);
            }

            options.DefaultEntryOptions = DefaultPolicy.Fold(options.DefaultEntryOptions, Entry);
            _ = valkey.Iter(_ => Seq(options.DefaultEntryOptions, options.TagsDefaultEntryOptions).Iter(static entry =>
                (entry.SetSkipMemoryCache().ReThrowDistributedCacheExceptions, entry.ReThrowSerializationExceptions) = (true, true)));
            cache = new FusionCache(options, memoryCache: memory, logger: loggers.CreateLogger<FusionCache>());

            Dictionary<(string Region, Type ValueType), RegisteredCodec> registered = [];
            Dictionary<string, List<string>> byRegion = new(StringComparer.Ordinal);
            Dictionary<Type, List<RegisteredCodec>> byEntryType = [];
            foreach (RegisteredCodec codec in address.Codecs) {
                registered[(codec.Region, codec.ValueType)] = codec;
                if (!byRegion.TryGetValue(codec.Region, out List<string>? ids)) {
                    ids = [];
                    byRegion[codec.Region] = ids;
                }

                ids.Add(codec.Identity);
                if (!byEntryType.TryGetValue(codec.DistributedEntryType, out List<RegisteredCodec>? group)) {
                    group = [];
                    byEntryType[codec.DistributedEntryType] = group;
                }

                group.Add(codec);
            }

            _registered = registered.ToFrozenDictionary();
            _regionCodecIds = byRegion.ToFrozenDictionary(static pair => pair.Key, static pair => pair.Value.ToImmutableArray(), StringComparer.Ordinal);
            FrozenDictionary<Type, IRegisteredCodecAdapter> adapters = byEntryType.ToFrozenDictionary(
                static pair => pair.Key,
                static pair => pair.Value[0].CreateAdapter(toSeq(pair.Value)));

            if (address.Distributed.ToNullable() is { } held) {
                ValkeyConnection connection = valkey.IfNone(() => connections[held.Configuration]);
                FusionCacheSystemTextJsonSerializer json = new(new JsonSerializerOptions(address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions())) {
                    TypeInfoResolverChain = { new DefaultJsonTypeInfoResolver() },
                });
                IFusionCacheSerializer serializer = valkey.IsSome || adapters.Count > 0 || address.AllowAdHocCodecs
                    ? new FusionCacheSerializer(json, binaryTags: valkey.IsSome, adapters)
                    : json;
                RedisCache redis = new(new RedisCacheOptions {
                    ConnectionMultiplexerFactory = () => Task.FromResult<IConnectionMultiplexer>(connection.Multiplexer),
                });
                distributed = redis;
                _ = cache
                    .SetupDistributedCache(redis, serializer)
                    .SetupDistributedLocker(new CacheLocker(connection));
            }

            _ = backplane.Iter(configuration => {
                ValkeyConnection connection = valkey.IfNone(() => connections[configuration]);
                _ = cache.SetupBackplane(new RedisBackplane(
                    new RedisBackplaneOptions { ConnectionMultiplexerFactory = () => Task.FromResult<IConnectionMultiplexer>(connection.Multiplexer) },
                    loggers.CreateLogger<RedisBackplane>()));
            });

            _memory = memory;
            _distributed = distributed;
            Cache = cache;
            Hybrid = new FusionHybridCache(cache);
            FreshLookupOptions = cache.DefaultEntryOptions.Duplicate().SetAllowStaleOnReadOnly(false);
            StaleLookupOptions = cache.DefaultEntryOptions.Duplicate().SetAllowStaleOnReadOnly(true);
        } catch {
            cache?.Dispose();
            distributed?.Dispose();
            memory?.Dispose();
            throw;
        }
    }

    internal IFusionCache Cache { get; }

    internal HybridCache Hybrid { get; }

    internal Option<ValkeyConnection> Valkey { get; }

    internal Option<CacheEntryPolicy> DefaultPolicy { get; }

    internal bool AllowsAdHocCodecs { get; }

    internal FusionCacheEntryOptions FreshLookupOptions { get; }

    internal FusionCacheEntryOptions StaleLookupOptions { get; }

    internal static IO<CacheTiers> Open(TieredCacheAddress address, Option<ValkeyConnection> valkey = default)
        => IO.lift(address.Validated()
                .Bind(valid => Fault
                    .Unless(valkey.IsNone || !valid.DefaultPolicy.Exists(static policy => policy.Size.IsSome),
                        DataReason.Unsupported,
                        (Name: valid.Name, Policy: valid.DefaultPolicy))
                    .Map(_ => valid)))
            .Bind(valid => IO.liftAsync(async env => {
                Option<ILoggerFactory> loggerFactory = valid.Connection.Bind(static held => held.Loggers) || valid.Loggers;
                List<(string Configuration, ValkeyConnection Connection)> opened = [];
                try {
                    if (valkey.IsNone) {
                        Seq<string> configurations = toSeq(
                            (valid.Distributed.Map(static held => held.Configuration).ToSeq() + valid.Invalidation.ToSeq())
                            .Distinct(StringComparer.Ordinal)).Strict();
                        foreach (string configuration in configurations) {
                            ValkeyConnection connection = await ValkeyConnection.Open(
                                    configuration,
                                    valid.Connection,
                                    static parsed => (parsed.AbortOnConnectFail, parsed.BacklogPolicy) = (false, BacklogPolicy.FailFast),
                                    loggerFactory,
                                    valid.Tracing)
                                .RunAsync(env)
                                .ConfigureAwait(false);
                            opened.Add((configuration, connection));
                        }
                    }

                    return new CacheTiers(valid, valkey, toHashMap(opened), loggerFactory.IfNone(NullLoggerFactory.Instance));
                } catch {
                    foreach ((_, ValkeyConnection connection) in opened)
                        await connection.DisposeAsync().ConfigureAwait(false);
                    throw;
                }
            }));

    public async ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;

        try {
            Cache.Dispose();
        } finally {
            try {
                _distributed?.Dispose();
            } finally {
                try {
                    _memory?.Dispose();
                } finally {
                    await Valkey.Match(
                        Some: static held => held.DisposeAsync(),
                        None: () => new ValueTask(Task.WhenAll(toSeq(_connections.Values).Map(static held => held.DisposeAsync().AsTask())))).ConfigureAwait(false);
                }
            }
        }
    }

    // --- [CODECS & KEYS]

    internal Option<RegisteredCodec<TValue>> FindCodec<TValue>(string region) {
        if (_registered.TryGetValue((region, typeof(TValue)), out RegisteredCodec? held) && held is RegisteredCodec<TValue> typed)
            return Some(typed);
        return None;
    }

    internal Seq<string> KeysForRemoval(string region, string key) {
        List<string> keys = [Scoped(region, key)];
        if (_regionCodecIds.TryGetValue(region, out ImmutableArray<string> codecIds)) {
            foreach (string codecId in codecIds)
                keys.Add(RegisteredKey(region, codecId, key));
        }

        if (AllowsAdHocCodecs && Valkey.IsNone && _hasDistributed) {
            keys.Add(AdHocKey(region, CodecKind.MsgPack, key));
            keys.Add(AdHocKey(region, CodecKind.Cbor, key));
        }

        return toSeq(keys);
    }

    // --- [ENTRIES]

    internal static Fin<Option<CacheEntryPolicy>> MergePolicy(Option<CacheEntryPolicy> defaults, Option<CacheEntryPolicy> current, bool allowSize) {
        if (current.Exists(static policy => policy.Size.IsSome) && !allowSize)
            return Fault.Of(DataReason.Unsupported, (Policy: current, Reason: "memory size requires an enabled memory cache"));
        return defaults.Match(
            Some: left => current.Match(
                Some: right => Combine(left, right).Validated().Map(Some),
                None: () => left.Validated().Map(Some)),
            None: () => current.Match<Fin<Option<CacheEntryPolicy>>>(
                Some: static right => right.Validated().Map(Some),
                None: static () => Option<CacheEntryPolicy>.None));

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

    internal static string Scoped(Option<string> region, string name) => $"{region.Map(Uri.EscapeDataString).IfNone("")}:{name}";

    internal static string Unscope(string region, string tag) {
        string prefix = $"{Uri.EscapeDataString(region)}:";
        return tag.StartsWith(prefix, StringComparison.Ordinal) ? tag[prefix.Length..] : tag;
    }

    internal static string RegisteredKey(string region, string codecId, string key)
        => $"v2:reg:{Uri.EscapeDataString(region)}:{Uri.EscapeDataString(codecId)}:{key}";

    internal static string AdHocKey(string region, CodecKind kind, string key)
        => $"v2:raw:{Uri.EscapeDataString(region)}:{Uri.EscapeDataString(kind.Key)}:{key}";

    internal static TimeSpan Clamped(NodaTime.Duration span) => span >= s_maxSpan ? TimeSpan.MaxValue : span.ToTimeSpan();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
[GenerateShapeFor<RegisteredWireEnvelope>]
internal sealed partial class FusionCacheSerializer(
    FusionCacheSystemTextJsonSerializer fallback,
    bool binaryTags,
    FrozenDictionary<Type, IRegisteredCodecAdapter> adapters) : IFusionCacheSerializer {
    private static readonly MessagePackSerializer s_serializer = new() { SerializeDefaultValues = SerializeDefaultValuesPolicy.Required };

    private ITypeShape<T>? BuiltInShape<T>()
        => typeof(T) == typeof(FusionCacheDistributedEntry<EncodedBytes>)
            || (binaryTags && typeof(T) == typeof(FusionCacheDistributedEntry<long>))
            ? (ITypeShape<T>?)GeneratedTypeShapeProvider.GetTypeShape(typeof(T))
            : null;

    private static ITypeShape<RegisteredWireEnvelope> EnvelopeShape()
        => GeneratedTypeShapeProvider.GetTypeShape(typeof(RegisteredWireEnvelope)) is ITypeShape<RegisteredWireEnvelope> shape
            ? shape
            : throw Fault.Of(DataReason.Corrupt, typeof(RegisteredWireEnvelope)).ToException();

    public byte[] Serialize<T>(T? obj) {
        if (obj is not null && adapters.TryGetValue(typeof(T), out IRegisteredCodecAdapter? adapter)) {
            RegisteredWireEnvelope envelope = adapter.Marshal(obj);
            return s_serializer.Serialize(in envelope, EnvelopeShape(), CancellationToken.None);
        }

        return BuiltInShape<T>() is { } shape ? s_serializer.Serialize(in obj, shape, CancellationToken.None) : fallback.Serialize(obj);
    }

    public T? Deserialize<T>(byte[] data) {
        if (adapters.TryGetValue(typeof(T), out IRegisteredCodecAdapter? adapter)) {
            RegisteredWireEnvelope? envelope = s_serializer.Deserialize(data, EnvelopeShape(), CancellationToken.None);
            return envelope is null ? default : (T)adapter.Unmarshal(envelope);
        }

        return BuiltInShape<T>() is { } shape ? s_serializer.Deserialize(data, shape, CancellationToken.None) : fallback.Deserialize<T>(data);
    }

    public ValueTask<byte[]> SerializeAsync<T>(T? obj, CancellationToken token = default) {
        if (obj is not null && adapters.TryGetValue(typeof(T), out IRegisteredCodecAdapter? adapter)) {
            RegisteredWireEnvelope envelope = adapter.Marshal(obj);
            return new(s_serializer.Serialize(in envelope, EnvelopeShape(), token));
        }

        return BuiltInShape<T>() is { } shape ? new(s_serializer.Serialize(in obj, shape, token)) : fallback.SerializeAsync(obj, token);
    }

    public ValueTask<T?> DeserializeAsync<T>(byte[] data, CancellationToken token = default) {
        if (adapters.TryGetValue(typeof(T), out IRegisteredCodecAdapter? adapter)) {
            RegisteredWireEnvelope? envelope = s_serializer.Deserialize(data, EnvelopeShape(), token);
            return new(envelope is null ? default : (T)adapter.Unmarshal(envelope));
        }

        return BuiltInShape<T>() is { } shape ? new(s_serializer.Deserialize(data, shape, token)) : fallback.DeserializeAsync<T>(data, token);
    }
}
