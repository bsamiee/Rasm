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

public sealed record CacheEntry<TKey, TValue>(
    string Region, TKey Key, Option<StoreCodec<TValue>> Codec = default, Option<string> WireIdentity = default)
    where TKey : notnull {
    public Operation<CacheLookup<TValue>> Lookup(bool allowStale = false)
        => new(Replay.Idempotent, (target, scope, _) => OutsideBatch(target, scope).Bind(_ => target.LookupCache(this, allowStale)));

    public Operation<TValue> GetOrAdd(Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy = default)
        => GetOrAdd(_ => factory().Map<CacheFillResult<TValue>>(static value => new CacheFillResult<TValue>.Modified(value)), policy);

    public Operation<TValue> GetOrAdd(Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy = default)
        => Write(Replay.Once, policy, target => target.GetOrAddCache(this, factory, policy));

    public Operation<Unit> Set(TValue value, Option<CacheEntryPolicy> policy = default)
        => Write(Replay.Idempotent, policy, target => target.SetCache(this, value, policy));

    private Operation<TResult> Write<TResult>(Replay replay, Option<CacheEntryPolicy> policy, Func<StoreInterpreter, Fin<Execution<TResult>>> execute)
        => new(replay, () => {
            Fin<Option<CacheEntryPolicy>> valid = policy.Traverse(static entry => entry.Validated()).As();
            return (target, scope, _) => (Scope.Writable(scope), OutsideBatch(target, scope), valid)
                .Apply(static (_, _, _) => unit).As().Bind(_ => execute(target));
        });

    private Fin<Unit> OutsideBatch(StoreInterpreter target, Option<Scope> scope)
        => Fault.Unless(!scope.Exists(static held => held is Scope.Batch), StorageReason.Unsupported, (Engine: target.GetType(), Region, Scope: scope));
}

public static class Cache {
    public static CacheEntry<TKey, TValue> Entry<TKey, TValue>(string region, TKey key) where TKey : notnull => new(region, key);

    public static CacheEntry<string, TValue> Entry<TValue>(string region, string key, StoreCodec<TValue> codec, Option<string> wireIdentity = default)
        => new(region, key, Some(codec), wireIdentity);

    public static Operation<Unit> Evict<TKey>(string region, TKey key) where TKey : notnull => ChangeKey(region, key, CacheRemoval.Evict);

    public static Operation<Unit> Expire<TKey>(string region, TKey key) where TKey : notnull => ChangeKey(region, key, CacheRemoval.Expire);

    public static Operation<Unit> Remove<TKey>(string region, TKey key) where TKey : notnull => ChangeKey(region, key, CacheRemoval.Remove);

    public static Operation<Unit> EvictTag(string region, string tag) => EvictTags(region, Seq(tag));

    public static Operation<Unit> EvictTags(string region, Seq<string> tags)
        => Fault.Unless(tags.ForAll(static tag => !string.IsNullOrEmpty(tag)), StorageReason.Invalid, (Region: region, Tags: tags))
            .Map(_ => toSeq(tags.Distinct(StringComparer.Ordinal)).Strict())
            .Writing(Replay.Idempotent, (target, unique) => target.EvictTags(region, unique));

    public static Operation<Unit> Retain<TKey>(string region, Func<TKey, bool> keep) where TKey : notnull
        => Operation.Write(Replay.Idempotent, target => target.Retain(region, keep));

    private static Operation<Unit> ChangeKey<TKey>(string region, TKey key, CacheRemoval mode) where TKey : notnull
        => Operation.Write(Replay.Idempotent, target => target.RemoveCache(region, key, mode));
}
