using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Atomic;
using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Data;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MemoryInterpreter(IO<Instant> now, MemoryAddress address, FavorWarmPartition fallback, Map<string, FavorWarmPartition> capacities) : StoreInterpreter(now) {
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
                    ? typed.GetOrAdd(key, factory, address.Lifetime(policy), policy.ToSeq().Bind(static stated => stated.Tags))
                    : IO.fail<TValue>(Fault.Of(DataReason.Invalid, (Region: region, Key: typeof(TKey), Value: typeof(TValue)))))
                .Map(IO.pure));

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => GetOrAdd(region, key, factory, policy);

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Evict(region, key);

    protected internal override Fin<IO<IO<Unit>>> Evict<TKey>(string region, TKey key) => Changed(region, held => held.Evict(key));

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Changed(region, held => held.EvictTag(tag));

    protected internal override Fin<IO<IO<Unit>>> Retain<TKey>(string region, Func<TKey, bool> keep) => Changed(region, held => held.Retain(keep));

    private Fin<IO<IO<Unit>>> Changed(string region, Func<Region, Fin<Unit>> change) => IO.lift(() => _regions.Find(region).Map(change).IfNone(unit)).Map(IO.pure);

    private abstract class Region {
        internal abstract Fin<Unit> Evict<TKey>(TKey key);

        internal abstract Fin<Unit> Retain<TKey>(Func<TKey, bool> keep);

        internal abstract Fin<Unit> EvictTag(string tag);
    }

    private sealed class Region<TKey, TValue>(string name, ICapacityPartition capacity) : Region where TKey : notnull {
        private readonly ICache<TKey, Entry> _entries = new ConcurrentLruBuilder<TKey, Entry>().WithCapacity(capacity).WithExpireAfter(new Expiry()).Build();

        internal override Fin<Unit> Evict<TOther>(TOther key)
            => key is TKey held ? ignore(_entries.TryRemove(held)) : Fault.Of(DataReason.Invalid, (Region: name, Key: typeof(TOther), Held: typeof(TKey)));

        internal override Fin<Unit> Retain<TOther>(Func<TOther, bool> keep)
            => keep is Func<TKey, bool> typed ? Dropped(entry => !typed(entry.Key)) : Fault.Of(DataReason.Invalid, (Region: name, Key: typeof(TOther), Held: typeof(TKey)));

        internal override Fin<Unit> EvictTag(string tag) => Dropped(entry => entry.Value.Tags.Exists(held => string.Equals(held, tag, StringComparison.Ordinal)));

        internal IO<TValue> GetOrAdd(TKey key, Func<IO<TValue>> factory, BitFaster.Caching.Duration lifetime, Seq<string> tags)
            => IO.liftVAsync(env => {
                Entry entry = _entries.GetOrAdd(
                    key,
                    static (_, spec) => new Entry(spec.Lifetime, spec.Tags),
                    (Lifetime: lifetime, Tags: tags));
                ValueTask<TValue> pending = entry.Value.GetValueAsync(
                    key,
                    static (held, load) => IO.lift(load.Factory)
                        .Flatten()
                        .IfFail(error => {
                            _ = load.Entries.TryRemove(KeyValuePair.Create(held, load.Entry));
                            return IO.fail<TValue>(error);
                        })
                        .RunAsync(CancellationToken.None)
                        .AsTask(),
                    (Entries: _entries, Entry: entry, Factory: factory));
                return pending.IsCompletedSuccessfully ? pending : new ValueTask<TValue>(pending.AsTask().WaitAsync(env.Token));
            });

        private Unit Dropped(Func<KeyValuePair<TKey, Entry>, bool> spent) => toSeq(_entries).Filter(spent).Strict().Iter(entry => ignore(_entries.TryRemove(entry)));

        private sealed class Entry(BitFaster.Caching.Duration lifetime, Seq<string> tags) {
            internal AsyncAtomicFactory<TKey, TValue> Value { get; } = new();

            internal BitFaster.Caching.Duration Lifetime { get; } = lifetime;

            internal Seq<string> Tags { get; } = tags;
        }

        private sealed class Expiry : IExpiryCalculator<TKey, Entry> {
            public BitFaster.Caching.Duration GetExpireAfterCreate(TKey key, Entry value) => value.Lifetime;

            public BitFaster.Caching.Duration GetExpireAfterRead(TKey key, Entry value, BitFaster.Caching.Duration current) => current;

            public BitFaster.Caching.Duration GetExpireAfterUpdate(TKey key, Entry value, BitFaster.Caching.Duration current) => value.Lifetime;
        }
    }
}
