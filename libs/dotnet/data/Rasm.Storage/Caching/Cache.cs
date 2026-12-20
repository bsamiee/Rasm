using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Caching;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CacheRemoval {
    Evict,
    Expire,
    Remove,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record CacheLookup<TValue> {
    public sealed record Fresh(TValue Value) : CacheLookup<TValue>;

    public sealed record Stale(TValue Value) : CacheLookup<TValue>;

    public sealed record Miss : CacheLookup<TValue>;

    public Option<TValue> Present
        => this switch {
            Fresh { Value: var value } => Some(value),
            Stale { Value: var value } => Some(value),
            Miss => None,
        };
}

public sealed record CacheValidator(Option<string> ETag = default, Option<Instant> LastModified = default) {
    public bool IsEmpty => ETag.IsNone && LastModified.IsNone;

    public Fin<CacheValidator> Validated() => Fault.Unless(ETag.ForAll(static tag => !string.IsNullOrWhiteSpace(tag)), StorageReason.Invalid, this).Map(_ => this);
}

public sealed record CacheFillContext<TValue>(Option<TValue> StaleValue, CacheValidator Validator, Seq<string> StaleTags);

public closed record CacheFillResult<TValue> {
    public sealed record Modified(TValue Value, Option<CacheValidator> Validator = default, Option<CacheEntryPolicy> Policy = default) : CacheFillResult<TValue>;

    public sealed record NotModified(Option<CacheEntryPolicy> Policy = default) : CacheFillResult<TValue>;
}

public sealed record CacheEntryPolicy(
    Option<NodaTime.Duration> Expiry = default,
    Option<NodaTime.Duration> FailSafeMax = default,
    Option<NodaTime.Duration> SoftTimeout = default,
    Seq<string> Tags = default,
    Option<NodaTime.Duration> HardTimeout = default,
    Option<NodaTime.Duration> Jitter = default,
    Option<float> EagerRefresh = default) {
    public Option<NodaTime.Duration> FailSafeThrottle { get; init; }

    public Option<long> Size { get; init; }

    public Fin<CacheEntryPolicy> Validated()
        => Fault
            .Unless(
                Seq(Expiry, FailSafeMax, FailSafeThrottle, SoftTimeout, HardTimeout, Jitter).ForAll(static span => span.ForAll(static held => held > NodaTime.Duration.Zero))
                    && EagerRefresh.ForAll(static ratio => ratio is > 0f and < 1f)
                    && Size.ForAll(static size => size >= 1L)
                    && Tags.ForAll(static tag => !string.IsNullOrEmpty(tag))
                    && !SoftTimeout.Exists(soft => HardTimeout.Exists(hard => soft > hard))
                    && !Expiry.Exists(duration => FailSafeMax.Exists(max => max < duration))
                    && !FailSafeThrottle.Exists(throttle => FailSafeMax.Exists(max => throttle > max)),
                StorageReason.Invalid,
                this)
            .Map(_ => this);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Cache {
    public static Operation<CacheLookup<TValue>> Lookup<TKey, TValue>(string region, TKey key, bool allowStale = false) where TKey : notnull
        => Read(region, target => target.LookupCache<TKey, TValue>(region, key, allowStale));

    public static Operation<CacheLookup<TValue>> Lookup<TValue>(string region, string key, StoreCodec<TValue> codec, bool allowStale = false)
        => Read(region, target => target.LookupCache(region, key, codec, allowStale));

    public static Operation<TValue> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy = default) where TKey : notnull
        => Entry(Replay.Once, region, policy, target => target.GetOrAdd(region, key, factory, policy));

    public static Operation<TValue> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy = default)
        => Entry(Replay.Once, region, policy, target => target.GetOrAdd(region, key, factory, codec, policy));

    public static Operation<TValue> GetOrAdd<TKey, TValue>(string region, TKey key, Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory,
        Option<CacheEntryPolicy> policy = default) where TKey : notnull
        => Entry(Replay.Once, region, policy, target => target.GetOrAddConditional(region, key, factory, policy));

    public static Operation<TValue> GetOrAdd<TValue>(string region, string key, Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory,
        StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy = default)
        => Entry(Replay.Once, region, policy, target => target.GetOrAddConditional(region, key, factory, codec, policy));

    public static Operation<Unit> Set<TKey, TValue>(string region, TKey key, TValue value, Option<CacheEntryPolicy> policy = default) where TKey : notnull
        => Entry(Replay.Idempotent, region, policy, target => target.SetCache(region, key, value, policy));

    public static Operation<Unit> Set<TValue>(string region, string key, TValue value, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy = default)
        => Entry(Replay.Idempotent, region, policy, target => target.SetCache(region, key, value, codec, policy));

    public static Operation<Unit> Evict<TKey>(string region, TKey key) where TKey : notnull => ChangeKey(region, key, CacheRemoval.Evict);

    public static Operation<Unit> Expire<TKey>(string region, TKey key) where TKey : notnull => ChangeKey(region, key, CacheRemoval.Expire);

    public static Operation<Unit> Remove<TKey>(string region, TKey key) where TKey : notnull => ChangeKey(region, key, CacheRemoval.Remove);

    public static Operation<Unit> EvictTag(string region, string tag)
        => Fault.Unless(!string.IsNullOrEmpty(tag), StorageReason.Invalid, (Region: region, Tag: tag))
            .Writing(Replay.Idempotent, (target, _) => target.EvictTag(region, tag));

    public static Operation<Unit> EvictTags(string region, Seq<string> tags)
        => Fault.Unless(tags.ForAll(static tag => !string.IsNullOrEmpty(tag)), StorageReason.Invalid, (Region: region, Tags: tags))
            .Map(_ => toSeq(tags.Distinct(StringComparer.Ordinal)).Strict())
            .Writing(Replay.Idempotent, (target, unique) => target.EvictTags(region, unique));

    public static Operation<Unit> Retain<TKey>(string region, Func<TKey, bool> keep) where TKey : notnull
        => Operation.Write(Replay.Idempotent, target => target.Retain(region, keep));

    private static Operation<Unit> ChangeKey<TKey>(string region, TKey key, CacheRemoval mode) where TKey : notnull
        => Operation.Write(Replay.Idempotent, target => key is string text ? target.RemoveCacheKey(region, text, mode) : target.RemoveCache(region, key, mode));

    private static Operation<T> Read<T>(string region, Func<StoreInterpreter, Fin<IO<IO<T>>>> lookup)
        => new(Replay.Idempotent, (target, scope, _) => Fault
            .Unless(!scope.Exists(static held => held is Scope.Batch), StorageReason.Unsupported, (Engine: target.GetType(), Region: region, Scope: scope))
            .Bind(_ => lookup(target)));

    private static Operation<T> Entry<T>(Replay replay, string region, Option<CacheEntryPolicy> policy, Func<StoreInterpreter, Fin<IO<IO<T>>>> execute)
        => new(replay, () => {
            Fin<Unit> valid = policy.Traverse(static stated => stated.Validated()).As().Map(static _ => unit);
            return (target, scope, _) => (
                    Scope.Writable(scope),
                    Fault.Unless(!scope.Exists(static held => held is Scope.Batch), StorageReason.Unsupported, (Engine: target.GetType(), Region: region, Scope: scope)),
                    valid)
                .Apply(static (_, _, _) => unit)
                .As()
                .Bind(_ => execute(target));
        });
}
