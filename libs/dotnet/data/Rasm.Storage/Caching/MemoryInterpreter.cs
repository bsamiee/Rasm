using BitFaster.Caching.Lru;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Caching;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MemoryInterpreter(IO<Instant> now, Option<NodaTime.Duration> defaultExpiry, FavorWarmPartition fallback, Map<string, FavorWarmPartition> capacities)
    : StoreInterpreter(now) {
    private readonly Lock _regionGate = new();
    private HashMap<string, CacheRegion> _regions;
    private Task? _closing;

    protected internal override StoreCapabilities Capabilities => StoreCapabilities.Cache | StoreCapabilities.LocalCache;

    public override async ValueTask DisposeAsync() {
        Task closing;
        lock (_regionGate) {
            _closing ??= CloseAsync();
            closing = _closing;
        }

        try {
            await closing.ConfigureAwait(false);
        } finally {
            await base.DisposeAsync().ConfigureAwait(false);
        }
    }

    private Task CloseAsync() {
        Seq<CacheRegion> remaining = toSeq(_regions.Values).Strict();
        _regions = default;
        return Task.WhenAll(remaining.Select(static region => region.DisposeAsync().AsTask()));
    }

    protected internal override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TKey, TValue>(string region, TKey key, bool allowStale)
        => IO.lift(() => FindRegion(region))
            .Bind(found => found.Match(
                Some: held => held is CacheRegion<TKey, TValue> typed
                    ? typed.Lookup(key, Now)
                    : IO.fail<CacheLookup<TValue>>(Fault.Of(StorageReason.Invalid, (Region: region, Key: typeof(TKey), Value: typeof(TValue)))),
                None: static () => IO.pure<CacheLookup<TValue>>(new CacheLookup<TValue>.Miss())))
            .Map(IO.pure);

    protected internal override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TValue>(string region, string key, StoreCodec<TValue> codec, bool allowStale)
        => LookupCache<string, TValue>(region, key, allowStale);

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy)
        => SupportedPolicy(region, policy)
            .Map(_ => ResolvedCacheRegion<TKey, TValue>(region)
                .Bind(typed => typed.GetOrAdd(key, factory, Now, policy, defaultExpiry))
                .Map(IO.pure));

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => GetOrAdd(region, key, factory, policy);

    protected internal override Fin<IO<IO<Unit>>> SetCache<TKey, TValue>(string region, TKey key, TValue value, Option<CacheEntryPolicy> policy)
        => SupportedPolicy(region, policy)
            .Map(_ => ResolvedCacheRegion<TKey, TValue>(region)
                .Bind(typed => typed.Set(key, value, Now, policy, defaultExpiry))
                .Map(IO.pure));

    protected internal override Fin<IO<IO<Unit>>> SetCache<TValue>(string region, string key, TValue value, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => SetCache(region, key, value, policy);

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Evict(region, key);

    protected internal override Fin<IO<IO<Unit>>> Evict<TKey>(string region, TKey key) => RemoveCache(region, key, CacheRemoval.Evict);

    protected internal override Fin<IO<IO<Unit>>> RemoveCacheKey(string region, string key, CacheRemoval mode) => RemoveCache(region, key, mode);

    protected internal override Fin<IO<IO<Unit>>> RemoveCache<TKey>(string region, TKey key, CacheRemoval mode)
        => mode switch {
            CacheRemoval.Expire => Fault.Of(StorageReason.Unsupported, (Engine: typeof(MemoryInterpreter), Region: region, Mode: mode)),
            CacheRemoval.Evict => Changed(region, (held, _) => held.Remove(key, cancelRunning: false)),
            CacheRemoval.Remove => Changed(region, (held, _) => held.Remove(key, cancelRunning: true)),
        };

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => EvictTags(region, [tag]);

    protected internal override Fin<IO<IO<Unit>>> EvictTags(string region, Seq<string> tags)
        => tags.IsEmpty ? IO.pure(IO.pure(unit)) : Changed(region, (held, _) => IO.lift(held.EvictTags(tags)));

    protected internal override Fin<IO<IO<Unit>>> Retain<TKey>(string region, Func<TKey, bool> keep) => Changed(region, (held, at) => IO.lift(held.Retain(keep, at)));

    private static Fin<Unit> SupportedPolicy(string region, Option<CacheEntryPolicy> policy)
        => Fault.Unless(
            policy.ForAll(static held => held is {
                FailSafeMax.IsNone: true,
                FailSafeThrottle.IsNone: true,
                SoftTimeout.IsNone: true,
                HardTimeout.IsNone: true,
                Jitter.IsNone: true,
                EagerRefresh.IsNone: true,
                Size.IsNone: true,
            }),
            StorageReason.Unsupported,
            (Engine: typeof(MemoryInterpreter), Region: region, Policy: policy));

    private IO<CacheRegion<TKey, TValue>> ResolvedCacheRegion<TKey, TValue>(string region) where TKey : notnull
        => IO.lift(() => {
            lock (_regionGate) {
                ObjectDisposedException.ThrowIf(_closing is not null, this);
                return _regions.Find(region).IfNone(() => {
                    CacheRegion created = new CacheRegion<TKey, TValue>(region, capacities.Find(region).IfNone(fallback));
                    _regions = _regions.Add(region, created);
                    return created;
                });
            }
        })
            .Bind(held => held is CacheRegion<TKey, TValue> typed
                ? IO.pure(typed)
                : IO.fail<CacheRegion<TKey, TValue>>(Fault.Of(StorageReason.Invalid, (Region: region, Key: typeof(TKey), Value: typeof(TValue)))));

    private Fin<IO<IO<Unit>>> Changed(string region, Func<CacheRegion, Instant, IO<Unit>> change)
        => Now.Bind(at => IO.lift(() => FindRegion(region)).Bind(found => found.Fold(unitIO, (_, held) => change(held, at)))).Map(IO.pure);

    private Option<CacheRegion> FindRegion(string region) {
        lock (_regionGate) {
            ObjectDisposedException.ThrowIf(_closing is not null, this);
            return _regions.Find(region);
        }
    }
}
