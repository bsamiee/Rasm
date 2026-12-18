using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Atomic;
using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Data;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MemoryInterpreter(IO<Instant> now, Option<NodaTime.Duration> defaultExpiry, FavorWarmPartition fallback, Map<string, FavorWarmPartition> capacities)
    : StoreInterpreter(now) {
    private readonly AtomHashMap<string, Region> _regions = AtomHashMap<string, Region>();

    protected internal override StoreCapabilities Capabilities => StoreCapabilities.Cache | StoreCapabilities.LocalCache;

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy)
        => Fault.Unless(
                policy.ForAll(static held => held is {
                    FailSafeMax.IsNone: true, SoftTimeout.IsNone: true, HardTimeout.IsNone: true, Jitter.IsNone: true, EagerRefresh.IsNone: true,
                }),
                DataReason.Unsupported,
                (Engine: typeof(MemoryInterpreter), Region: region, Policy: policy))
            .Map(_ => IO.lift(() => _regions.FindOrAdd(region, () => new Region<TKey, TValue>(region, capacities.Find(region).IfNone(fallback))))
                .Bind(held => held is Region<TKey, TValue> typed
                    ? typed.GetOrAdd(key, factory, Now, policy, defaultExpiry)
                    : IO.fail<TValue>(Fault.Of(DataReason.Invalid, (Region: region, Key: typeof(TKey), Value: typeof(TValue)))))
                .Map(IO.pure));

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => GetOrAdd(region, key, factory, policy);

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Evict(region, key);

    protected internal override Fin<IO<IO<Unit>>> Evict<TKey>(string region, TKey key) => Changed(region, (held, _) => held.Evict(key));

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Changed(region, (held, at) => held.EvictTag(tag, at));

    protected internal override Fin<IO<IO<Unit>>> Retain<TKey>(string region, Func<TKey, bool> keep) => Changed(region, (held, at) => held.Retain(keep, at));

    private Fin<IO<IO<Unit>>> Changed(string region, Func<Region, Instant, Fin<Unit>> change)
        => Now.Bind(at => IO.lift(() => _regions.Find(region).Map(held => change(held, at)).IfNone(unit))).Map(IO.pure);

    private abstract class Region {
        internal abstract Fin<Unit> Evict<TKey>(TKey key);

        internal abstract Fin<Unit> Retain<TKey>(Func<TKey, bool> keep, Instant at);

        internal abstract Fin<Unit> EvictTag(string tag, Instant at);
    }

    private sealed class Region<TKey, TValue>(string name, ICapacityPartition capacity) : Region where TKey : notnull {
        private readonly ICache<TKey, Entry> _entries = new ConcurrentLruBuilder<TKey, Entry>().WithCapacity(capacity).Build();

        internal override Fin<Unit> Evict<TOther>(TOther key)
            => key is TKey held ? ignore(_entries.TryRemove(held)) : Fault.Of(DataReason.Invalid, (Region: name, Key: typeof(TOther), Held: typeof(TKey)));

        internal override Fin<Unit> Retain<TOther>(Func<TOther, bool> keep, Instant at)
            => keep is Func<TKey, bool> typed ? Dropped(at, entry => !typed(entry.Key)) : Fault.Of(DataReason.Invalid, (Region: name, Key: typeof(TOther), Held: typeof(TKey)));

        internal override Fin<Unit> EvictTag(string tag, Instant at) => Dropped(at, entry => entry.Value.Tags.Exists(held => string.Equals(held, tag, StringComparison.Ordinal)));

        internal IO<TValue> GetOrAdd(TKey key, Func<IO<TValue>> factory, IO<Instant> now, Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry)
            => now.Bind(at => IO.liftVAsync(async env => {
                Entry entry = _entries.TryGet(key, out Entry? current) switch {
                    true when !current.Expired(at) => current,
                    true => ignore(_entries.TryRemove(KeyValuePair.Create(key, current))).Return(Added()),
                    false => Added(),
                };

                ValueTask<(TValue Value, Instant StoredAt)> pending = entry.Value.GetValueAsync(
                    key,
                    static (held, load) => IO.lift(load.Factory)
                        .Flatten()
                        .Bind(value => load.Now.Map(storedAt => (Value: value, StoredAt: storedAt)))
                        .IfFail(error => {
                            _ = load.Entries.TryRemove(KeyValuePair.Create(held, load.Entry));
                            return IO.fail<(TValue Value, Instant StoredAt)>(error);
                        })
                        .RunAsync(CancellationToken.None)
                        .AsTask(),
                    (Entries: _entries, Entry: entry, Factory: factory, Now: now));
                ValueTask<(TValue Value, Instant StoredAt)> waiting = pending.IsCompletedSuccessfully ? pending : new(pending.AsTask().WaitAsync(env.Token));
                return (await waiting.ConfigureAwait(false)).Value;

                Entry Added()
                    => _entries.GetOrAdd(key, static (_, spec) => new Entry(
                        spec.Policy.Bind(static stated => stated.Expiry) || spec.DefaultExpiry, spec.Policy.ToSeq().Bind(static stated => stated.Tags)),
                        (Policy: policy, DefaultExpiry: defaultExpiry));
            }));

        private Unit Dropped(Instant at, Func<KeyValuePair<TKey, Entry>, bool> spent)
            => toSeq(_entries).Filter(entry => entry.Value.Expired(at) || spent(entry)).Strict().Iter(entry => ignore(_entries.TryRemove(entry)));

        private sealed class Entry(Option<NodaTime.Duration> lifetime, Seq<string> tags) {
            internal AsyncAtomicFactory<TKey, (TValue Value, Instant StoredAt)> Value { get; } = new();

            internal bool Expired(Instant at) => lifetime.Exists(span => Value.IsValueCreated && at - Value.ValueIfCreated.StoredAt >= span);

            internal Seq<string> Tags { get; } = tags;
        }
    }
}
