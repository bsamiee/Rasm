using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Microsoft.VisualStudio.Threading;
using NodaTime;

namespace Rasm.Data.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CacheEntryPolicy(Option<NodaTime.Duration> Duration = default, Option<NodaTime.Duration> FailSafeMax = default,
    Option<NodaTime.Duration> SoftTimeout = default, Seq<string> Tags = default);

public sealed record MemoryAddress(int Capacity, Option<NodaTime.Duration> DefaultDuration = default, Map<string, int> RegionCapacities = default) : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(() => Fault.Unless(Capacity > 0 && RegionCapacities.ForAll(static capacity => capacity > 0), DataReason.Invalid, (Capacity, RegionCapacities))
            .Map(StoreInterpreter (_) => new MemoryInterpreter(now, this)));
}

internal sealed record CacheEntry<TValue>(AsyncLazy<TValue> Value, BitFaster.Caching.Duration Duration, Seq<string> Tags);

internal abstract record Region(string Name) {
    internal abstract Fin<Unit> Evict<TKey>(TKey key);

    internal abstract Fin<Unit> Retain<TKey>(Func<TKey, bool> keep);

    internal abstract Fin<Unit> EvictTag(string tag);
}

internal sealed record Region<TKey, TValue>(string Name, ICache<TKey, CacheEntry<TValue>> Held) : Region(Name) where TKey : notnull {
    internal override Fin<Unit> Evict<TOther>(TOther key)
        => key is TKey held ? ignore(Held.TryRemove(held)) : Fault.Of(DataReason.Invalid, (Region: Name, Key: typeof(TOther), Held: typeof(TKey)));

    internal override Fin<Unit> Retain<TOther>(Func<TOther, bool> keep)
        => keep is Func<TKey, bool> typed
            ? toSeq(Held).Filter(entry => !typed(entry.Key)).Strict().Iter(entry => ignore(Held.TryRemove(entry)))
            : Fault.Of(DataReason.Invalid, (Region: Name, Key: typeof(TOther), Held: typeof(TKey)));

    internal override Fin<Unit> EvictTag(string tag)
        => toSeq(Held).Filter(entry => entry.Value.Tags.Exists(held => string.Equals(held, tag, StringComparison.Ordinal))).Strict().Iter(entry => ignore(Held.TryRemove(entry)));

    internal IO<TValue> GetOrAdd(TKey key, Func<IO<TValue>> factory, BitFaster.Caching.Duration duration, Seq<string> tags)
        => IO.lift(env => Held.GetOrAdd(
                key,
                static (_, load) => new CacheEntry<TValue>(new AsyncLazy<TValue>(() => load.Factory().RunAsync(load.Env).AsTask(), joinableTaskFactory: null), load.Duration, load.Tags),
                (Factory: factory, Env: env, Duration: duration, Tags: tags)))
            .Bind(entry => IO.liftAsync(env => entry.Value.GetValueAsync(env.Token))
                .Catch(
                    _ => entry.Value.IsValueFactoryCompleted,
                    error => IO.lift(() => Held.TryRemove(KeyValuePair.Create(key, entry))).Bind(_ => IO.fail<TValue>(error))));
}

file sealed class EntryExpiry<TKey, TValue> : IExpiryCalculator<TKey, CacheEntry<TValue>> {
    internal static EntryExpiry<TKey, TValue> Instance { get; } = new();

    public BitFaster.Caching.Duration GetExpireAfterCreate(TKey key, CacheEntry<TValue> value) => value.Duration;

    public BitFaster.Caching.Duration GetExpireAfterRead(TKey key, CacheEntry<TValue> value, BitFaster.Caching.Duration current) => current;

    public BitFaster.Caching.Duration GetExpireAfterUpdate(TKey key, CacheEntry<TValue> value, BitFaster.Caching.Duration current) => value.Duration;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MemoryInterpreter(IO<Instant> now, MemoryAddress address) : StoreInterpreter(now) {
    private static readonly BitFaster.Caching.Duration s_century = BitFaster.Caching.Duration.FromDays(36_525);

    private readonly AtomHashMap<string, Region> _regions = AtomHashMap<string, Region>();

    internal Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy) where TKey : notnull
        => Fault.Unless(policy.ForAll(static held => held is { FailSafeMax.IsNone: true, SoftTimeout.IsNone: true }), DataReason.Unsupported, (Engine: typeof(MemoryInterpreter), Region: region, Policy: policy))
            .Map(_ => IO.lift(() => _regions.FindOrAdd(region, () => new Region<TKey, TValue>(region, new ConcurrentLruBuilder<TKey, CacheEntry<TValue>>()
                    .WithCapacity(address.RegionCapacities.Find(region).IfNone(address.Capacity))
                    .WithExpireAfter(EntryExpiry<TKey, TValue>.Instance)
                    .Build())))
                .Bind(held => held is Region<TKey, TValue> typed
                    ? typed.GetOrAdd(
                        key,
                        factory,
                        (policy.Bind(static stated => stated.Duration) || address.DefaultDuration).Map(static span => BitFaster.Caching.Duration.FromTimeSpan(span.ToTimeSpan())).IfNone(s_century),
                        policy.ToSeq().Bind(static stated => stated.Tags))
                    : IO.fail<TValue>(Fault.Of(DataReason.Invalid, (Region: region, Key: typeof(TKey), Value: typeof(TValue)))))
                .Staged());

    internal Fin<IO<IO<Unit>>> Changed(string region, Func<Region, Fin<Unit>> change) => IO.lift(() => _regions.Find(region).Map(change).IfNone(unit)).Staged();

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => GetOrAdd(region, key, factory, policy);

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Changed(region, held => held.Evict(key));

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Changed(region, held => held.EvictTag(tag));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Cache {
    public static Op<TValue> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy = default) where TKey : notnull
        => new Planned<TValue>(Idempotent: true, (target, scope) => (target, scope.Exists(static held => held is Scope.Batch)) switch {
            (MemoryInterpreter memory, false) => memory.GetOrAdd(region, key, factory, policy),
            _ => Fault.Of(DataReason.Unsupported, (Engine: target.GetType(), Region: region, Key: typeof(TKey), Scope: scope)),
        });

    public static Op<TValue> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy = default)
        => new Planned<TValue>(Idempotent: true, (target, scope) => Fault
            .Unless(!scope.Exists(static held => held is Scope.Batch), DataReason.Unsupported, (Engine: target.GetType(), Region: region, Key: key, Scope: scope))
            .Bind(_ => target.GetOrAdd(region, key, factory, codec, policy)));

    public static Op<Unit> Evict<TKey>(string region, TKey key) where TKey : notnull
        => new Planned<Unit>(Idempotent: true, (target, _) => (target, key) switch {
            (MemoryInterpreter memory, _) => memory.Changed(region, held => held.Evict(key)),
            (_, string text) => target.EvictKey(region, text),
            _ => Fault.Of(DataReason.Unsupported, (Engine: target.GetType(), Region: region, Key: typeof(TKey))),
        });

    public static Op<Unit> EvictTag(string region, string tag) => new Planned<Unit>(Idempotent: true, (target, _) => target.EvictTag(region, tag));

    public static Op<Unit> Retain<TKey>(string region, Func<TKey, bool> keep) where TKey : notnull
        => new Planned<Unit>(Idempotent: true, (target, _) => target is MemoryInterpreter memory
            ? memory.Changed(region, held => held.Retain(keep))
            : Fault.Of(DataReason.Unsupported, (Engine: target.GetType(), Region: region, Key: typeof(TKey))));
}
