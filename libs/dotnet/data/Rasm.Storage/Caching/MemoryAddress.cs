using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Storage.Caching;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MemoryAddress(int Capacity, Option<NodaTime.Duration> DefaultExpiry = default, Map<string, int> RegionCapacities = default) : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from valid in IO.lift(Fault.Unless(DefaultExpiry.ForAll(static span => span > NodaTime.Duration.Zero), StorageReason.Invalid, this))
           from partitions in IO.lift(() => (
                   Fallback: new FavorWarmPartition(Capacity),
                   Regions: RegionCapacities.Select(static size => new FavorWarmPartition(size))))
               .MapFail(error => Fault.Of(StorageReason.Invalid, this, inner: error))
           select (StoreInterpreter)new MemoryInterpreter(now, DefaultExpiry, partitions.Fallback, partitions.Regions);
}

internal sealed class MemoryInterpreter(IO<Instant> now, Option<NodaTime.Duration> defaultExpiry, FavorWarmPartition fallback, Map<string, FavorWarmPartition> capacities)
    : StoreInterpreter(now) {
    private readonly Lock _gate = new();
    private HashMap<string, CacheRegion> _regions;
    private Task? _closing;

    protected internal override StoreCapabilities Capabilities => StoreCapabilities.Cache | StoreCapabilities.LocalCache;

    public override async ValueTask DisposeAsync() {
        Task closing;
        lock (_gate) {
            _closing ??= CloseAsync();
            closing = _closing;
        }

        try {
            await closing.ConfigureAwait(false);
        } finally {
            await base.DisposeAsync().ConfigureAwait(false);
        }

        Task CloseAsync() {
            HashMap<string, CacheRegion> regions = _regions;
            _regions = default;
            return Task.WhenAll(regions.Values.Select(static region => region.DisposeAsync().AsTask()));
        }
    }

    protected internal override Fin<Execution<CacheLookup<TValue>>> LookupCache<TKey, TValue>(CacheEntry<TKey, TValue> entry, bool allowStale)
        => Execution.Direct(IO.lift(() => Region(entry, create: false)).Bind(held => held.Match(
            Some: region => region.Lookup(entry.Key, Now),
            None: static () => IO.pure<CacheLookup<TValue>>(new CacheLookup<TValue>.Miss()))));

    protected internal override Fin<Execution<TValue>> GetOrAddCache<TKey, TValue>(
        CacheEntry<TKey, TValue> entry, Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy)
        => Write(entry, policy, region => region.GetOrAdd(entry.Key, () => factory(new(None, new(), [])).Bind(result => result switch {
            CacheFillResult<TValue>.Modified(var value, _, var revised) => IO.lift(revised.Traverse(static stated => stated.Validated()).As()
                .Bind(valid => Supported(entry.Region, valid).Map(_ => (value, valid)))),
            CacheFillResult<TValue>.NotModified => IO.fail<(TValue, Option<CacheEntryPolicy>)>(Fault.Of(StorageReason.Invalid, entry.Key)),
        }), Now, policy, defaultExpiry));

    protected internal override Fin<Execution<Unit>> SetCache<TKey, TValue>(CacheEntry<TKey, TValue> entry, TValue value, Option<CacheEntryPolicy> policy)
        => Write(entry, policy, region => region.Set(entry.Key, value, Now, policy, defaultExpiry));

    private Fin<Execution<TResult>> Write<TKey, TValue, TResult>(
        CacheEntry<TKey, TValue> entry, Option<CacheEntryPolicy> policy, Func<CacheRegion<TKey, TValue>, IO<TResult>> write) where TKey : notnull
        => Supported(entry.Region, policy).Map(_ => Execution.Direct(
            IO.lift(() => Region(entry, create: true).Bind(static found => found.ToFin(Errors.Closed))).Bind(write)));

    protected internal override Fin<Execution<Unit>> RemoveCache<TKey>(string region, TKey key, CacheRemoval mode)
        => mode switch {
            CacheRemoval.Expire => Fault.Of(StorageReason.Unsupported, (Engine: typeof(MemoryInterpreter), Region: region, Mode: mode)),
            CacheRemoval.Evict or CacheRemoval.Remove => Changed(region, held => held.Remove(key, cancelRunning: mode is CacheRemoval.Remove)),
        };

    protected internal override Fin<Execution<Unit>> EvictTags(string region, Seq<string> tags)
        => tags.IsEmpty ? Execution.Direct(unitIO) : Changed(region, held => IO.lift(held.EvictTags(tags)));

    protected internal override Fin<Execution<Unit>> Retain<TKey>(string region, Func<TKey, bool> keep)
        => Changed(region, held => Now.Bind(at => IO.lift(held.Retain(keep, at))));

    private static Fin<Unit> Supported(string region, Option<CacheEntryPolicy> policy)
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

    private Fin<Option<CacheRegion<TKey, TValue>>> Region<TKey, TValue>(CacheEntry<TKey, TValue> entry, bool create) where TKey : notnull
        => Find(entry.Region, create ? Some<Func<CacheRegion>>(() => new CacheRegion<TKey, TValue>(entry.Region, capacities.Find(entry.Region).IfNone(fallback))) : None)
            .Traverse(found => found is CacheRegion<TKey, TValue> typed
                ? Fin.Succ(typed)
                : Fault.Of(StorageReason.Invalid, (entry.Region, Key: typeof(TKey), Value: typeof(TValue))))
            .As();

    private Execution<Unit> Changed(string region, Func<CacheRegion, IO<Unit>> change)
        => Execution.Direct(IO.lift(() => Find(region, None)).Bind(found => found.Match(Some: change, None: static () => unitIO)));

    private Option<CacheRegion> Find(string region, Option<Func<CacheRegion>> create) {
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_closing is not null, this);
            return _regions.Find(region) || create.Map(factory => {
                CacheRegion added = factory();
                _regions = _regions.Add(region, added);
                return added;
            });
        }
    }
}
