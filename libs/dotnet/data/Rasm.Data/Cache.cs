namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CacheEntryPolicy(
    Option<NodaTime.Duration> Expiry = default,
    Option<NodaTime.Duration> FailSafeMax = default,
    Option<NodaTime.Duration> SoftTimeout = default,
    Seq<string> Tags = default,
    Option<NodaTime.Duration> HardTimeout = default,
    Option<NodaTime.Duration> Jitter = default,
    Option<float> EagerRefresh = default) {
    public Fin<CacheEntryPolicy> Validated()
        => Fault
            .Unless(
                Seq(Expiry, FailSafeMax, SoftTimeout, HardTimeout, Jitter).ForAll(static span => span.ForAll(static held => held > NodaTime.Duration.Zero))
                    && EagerRefresh.ForAll(static ratio => ratio is > 0f and < 1f),
                DataReason.Invalid,
                this)
            .Map(_ => this);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Cache {
    public static Operation<TValue> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy = default) where TKey : notnull
        => Fill(region, policy, target => target.GetOrAdd(region, key, factory, policy));

    public static Operation<TValue> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy = default)
        => Fill(region, policy, target => target.GetOrAdd(region, key, factory, codec, policy));

    public static Operation<Unit> Evict<TKey>(string region, TKey key) where TKey : notnull => Operation.Write(Replay.Idempotent, target => target.Evict(region, key));

    public static Operation<Unit> EvictTag(string region, string tag) => Operation.Write(Replay.Idempotent, target => target.EvictTag(region, tag));

    public static Operation<Unit> Retain<TKey>(string region, Func<TKey, bool> keep) where TKey : notnull
        => Operation.Write(Replay.Idempotent, target => target.Retain(region, keep));

    private static Operation<T> Fill<T>(string region, Option<CacheEntryPolicy> policy, Func<StoreInterpreter, Fin<IO<IO<T>>>> fill)
        => new(Replay.Idempotent, (target, scope, _) =>
            from writable in Scope.Writable(scope)
            from supported in Fault.Unless(!scope.Exists(static held => held is Scope.Batch), DataReason.Unsupported, (Engine: target.GetType(), Region: region, Scope: scope))
            from valid in policy.Traverse(static stated => stated.Validated()).As()
            from plan in fill(target)
            select plan);
}
