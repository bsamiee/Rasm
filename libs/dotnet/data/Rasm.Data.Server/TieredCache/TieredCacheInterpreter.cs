using NodaTime;
using Rasm.Data.Server.Valkey;
using Rasm.Traversals;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Data.Server.TieredCache;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TieredCacheInterpreter(
    IO<Instant> now,
    CacheTiers tiered,
    Option<Func<ValueTask>> release = default,
    Option<CommandScope.Batch> batch = default) : StoreInterpreter(now) {
    internal const StoreCapabilities ValkeyCapabilities =
        StoreCapabilities.Batch | StoreCapabilities.Cache | StoreCapabilities.Watch | StoreCapabilities.ReadyWatch | StoreCapabilities.Publish;

    protected override StoreCapabilities Capabilities => tiered.Valkey.IsSome ? ValkeyCapabilities : StoreCapabilities.Cache;

    public override async ValueTask DisposeAsync() {
        await release.Match(Some: static dispose => dispose(), None: static () => ValueTask.CompletedTask).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => batch.IsSome
            ? IO.fail<TResult>(Fault.Of(DataReason.Invalid, (Engine: typeof(TieredCacheInterpreter), Scope: scope)))
            : scope switch {
                Scope.Batch => tiered.Valkey.Match(
                    Some: connection => connection.RunBatch(pending => plan(new TieredCacheInterpreter(Now, tiered, batch: Some(pending)))),
                    None: () => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Scope: scope)))),
                Scope.WriteTransaction or Scope.ReadTransaction => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Scope: scope))),
            };

    // --- [CACHE]

    protected override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TKey, TValue>(string region, TKey key, bool allowStale)
        => key is string text
            ? ResolvePlan<TValue>(region, text, None).Map(plan => Lookup(plan, allowStale).Map(IO.pure))
            : Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Key: typeof(TKey)));

    protected override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TValue>(string region, string key, StoreCodec<TValue> codec, bool allowStale)
        => ResolvePlan(region, key, Some(codec)).Map(plan => Lookup(plan, allowStale).Map(IO.pure));

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy)
        => key is string text
            ? ExecuteGetOrAdd(region, text, factory, None, policy)
            : Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Key: typeof(TKey)));

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => ExecuteGetOrAdd(region, key, factory, Some(codec), policy);

    protected override Fin<IO<IO<TValue>>> GetOrAddConditional<TKey, TValue>(string region, TKey key,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy)
        => key is string text
            ? ExecuteGetOrAddConditional(region, text, factory, None, policy)
            : Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Key: typeof(TKey)));

    protected override Fin<IO<IO<TValue>>> GetOrAddConditional<TValue>(string region, string key,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => ExecuteGetOrAddConditional(region, key, factory, Some(codec), policy);

    protected override Fin<IO<IO<Unit>>> SetCache<TKey, TValue>(string region, TKey key, TValue value, Option<CacheEntryPolicy> policy)
        => key is string text
            ? ExecuteSet(region, text, value, None, policy)
            : Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Key: typeof(TKey)));

    protected override Fin<IO<IO<Unit>>> SetCache<TValue>(string region, string key, TValue value, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => ExecuteSet(region, key, value, Some(codec), policy);

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => RemoveCacheKey(region, key, CacheRemoval.Evict);

    protected override Fin<IO<IO<Unit>>> RemoveCacheKey(string region, string key, CacheRemoval mode)
        => mode switch {
            CacheRemoval.Expire when tiered.Valkey.IsSome
                => Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Mode: mode)),
            CacheRemoval.Expire => tiered.KeysForRemoval(region, key)
                .IterM(target => IO.liftVAsync(env => tiered.Cache.ExpireAsync(target, token: env.Token).ToUnit()).MapFail(ValkeyConnection.Faulted))
                .Map(IO.pure),
            CacheRemoval.Evict or CacheRemoval.Remove => tiered.KeysForRemoval(region, key)
                .IterM(target => IO.liftVAsync(env => tiered.Cache.RemoveAsync(target, token: env.Token).ToUnit()).MapFail(ValkeyConnection.Faulted))
                .Map(IO.pure),
        };

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => IO.liftVAsync(env => tiered.Cache.RemoveByTagAsync(CacheTiers.Scoped(region, tag), token: env.Token).ToUnit())
            .MapFail(ValkeyConnection.Faulted)
            .Map(IO.pure);

    protected override Fin<IO<IO<Unit>>> EvictTags(string region, Seq<string> tags)
        => tags.Count switch {
            0 => IO.pure(IO.pure(unit)),
            1 => EvictTag(region, tags[0]),
            _ => IO.liftVAsync(env => tiered.Cache.RemoveByTagAsync(tags.Map(tag => CacheTiers.Scoped(region, tag)).AsEnumerable(), token: env.Token).ToUnit())
                .MapFail(ValkeyConnection.Faulted)
                .Map(IO.pure),
        };

    // --- [NOTICES]

    protected override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => tiered.Valkey.Match(Some: connection => connection.OpenWatch(Now, channel, prefix), None: () => base.OpenWatch(channel, prefix));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => tiered.Valkey.Match(
            Some: connection => batch.Match(
                Some: pending => connection.Publish(pending.Pending, channel, message),
                None: () => connection.Publish(connection.Database, channel, message)),
            None: () => base.Publish(channel, message));

    // --- [EXECUTION]

    private Fin<StoragePlan<TValue>> ResolvePlan<TValue>(string region, string key, Option<StoreCodec<TValue>> codec) {
        if (tiered.Valkey.IsSome) {
            return codec.Match<Fin<StoragePlan<TValue>>>(
                Some: stated => new StoragePlan<TValue>.Encoded(CacheTiers.Scoped(region, key), stated),
                None: () => Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Value: typeof(TValue))));
        }

        if (tiered.FindCodec<TValue>(region) is { IsSome: true } found) {
            return found.Match<Fin<StoragePlan<TValue>>>(
                Some: registration => codec.ForAll(stated => stated.Kind == registration.Kind)
                    ? new StoragePlan<TValue>.Registered(CacheTiers.RegisteredKey(region, registration.Identity, key), registration)
                    : Fault.Of(DataReason.Invalid, (Engine: typeof(TieredCacheInterpreter), Region: region, Expected: registration.Kind, Supplied: codec.Map(static c => c.Kind))),
                None: () => Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region)));
        }

        if (!tiered.Cache.HasDistributedCache)
            return new StoragePlan<TValue>.Direct(CacheTiers.Scoped(region, key));

        return codec.Match<Fin<StoragePlan<TValue>>>(
            Some: stated => stated.Kind == CodecKind.Json
                ? new StoragePlan<TValue>.Direct(CacheTiers.Scoped(region, key))
                : tiered.AllowsAdHocCodecs
                    ? new StoragePlan<TValue>.Encoded(CacheTiers.AdHocKey(region, stated.Kind, key), stated)
                    : Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Codec: stated.Kind)),
            None: () => Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Value: typeof(TValue))));
    }

    private (FusionCacheEntryOptions Entry, string[] Tags) EntryOptions(string region, Option<CacheEntryPolicy> merged) {
        FusionCacheEntryOptions entry = merged.Fold(tiered.Cache.DefaultEntryOptions, CacheTiers.Entry);
        string[] tags = merged.Match(
            Some: stated => stated.Tags.IsEmpty ? [] : [.. stated.Tags.Map(tag => CacheTiers.Scoped(region, tag))],
            None: static () => []);
        return (entry, tags);
    }

    private IO<CacheLookup<TValue>> Lookup<TValue>(StoragePlan<TValue> plan, bool allowStale)
        => plan switch {
            StoragePlan<TValue>.Registered { CacheKey: var cacheKey } => LookupStored<RegisteredEntry<TValue>, TValue>(cacheKey, allowStale, static entry => entry.Value),
            StoragePlan<TValue>.Direct { CacheKey: var cacheKey } => LookupStored<TValue, TValue>(cacheKey, allowStale, static value => value),
            StoragePlan<TValue>.Encoded { CacheKey: var cacheKey, Codec: var codec } => LookupStored<EncodedBytes, TValue>(cacheKey, allowStale, codec.Decode),
        };

    private IO<CacheLookup<TValue>> LookupStored<TStored, TValue>(string cacheKey, bool allowStale, Func<TStored, Fin<TValue>> decode)
        => IO.liftAsync<Fin<CacheLookup<TValue>>>(async env => {
                MaybeValue<TStored> fresh = await tiered.Cache.TryGetAsync<TStored>(cacheKey, options: tiered.FreshLookupOptions, token: env.Token).ConfigureAwait(false);
                if (fresh.HasValue)
                    return decode(fresh.Value).Map<CacheLookup<TValue>>(static value => new CacheLookup<TValue>.Fresh(value));
                if (!allowStale)
                    return new CacheLookup<TValue>.Miss();

                MaybeValue<TStored> stale = await tiered.Cache.TryGetAsync<TStored>(cacheKey, options: tiered.StaleLookupOptions, token: env.Token).ConfigureAwait(false);
                return stale.HasValue
                    ? decode(stale.Value).Map<CacheLookup<TValue>>(static value => new CacheLookup<TValue>.Stale(value))
                    : new CacheLookup<TValue>.Miss();
            })
            .MapFail(ValkeyConnection.Faulted)
            .Bind(IO.lift);

    private Fin<IO<IO<TValue>>> ExecuteGetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, Option<StoreCodec<TValue>> codec,
        Option<CacheEntryPolicy> policy)
        => (ResolvePlan(region, key, codec), CacheTiers.MergePolicy(tiered.DefaultPolicy, policy, allowSize: tiered.Valkey.IsNone))
            .Apply((plan, merged) => {
                (FusionCacheEntryOptions entry, string[] tags) = EntryOptions(region, merged);
                return (plan switch {
                    StoragePlan<TValue>.Registered { CacheKey: var cacheKey, Registration: var registration }
                        => Cached(cacheKey, entry, tags, () => factory().Map(value => new RegisteredEntry<TValue>(registration.Identity, value)))
                            .Map(static held => held.Value),
                    StoragePlan<TValue>.Direct { CacheKey: var cacheKey }
                        => Cached(cacheKey, entry, tags, factory),
                    StoragePlan<TValue>.Encoded { CacheKey: var cacheKey, Codec: var stated }
                        => Cached(cacheKey, entry, tags, () => factory().Bind(value => IO.lift(stated.Encode(value))))
                            .Bind(bytes => IO.lift(stated.Decode(bytes))),
                }).Map(IO.pure);
            })
            .As();

    private IO<TStored> Cached<TStored>(string cacheKey, FusionCacheEntryOptions entry, string[] tags, Func<IO<TStored>> create)
        => IO.liftVAsync(env => tiered.Cache.GetOrSetAsync<TStored>(
                cacheKey,
                (_, token) => create().RunAsync(token).AsTask(),
                options: entry,
                tags: tags.Length > 0 ? tags : null,
                token: env.Token))
            .MapFail(ValkeyConnection.Faulted);

    private Fin<IO<IO<TValue>>> ExecuteGetOrAddConditional<TValue>(string region, string key,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<StoreCodec<TValue>> codec, Option<CacheEntryPolicy> policy)
        => (ResolvePlan(region, key, codec), CacheTiers.MergePolicy(tiered.DefaultPolicy, policy, allowSize: tiered.Valkey.IsNone))
            .Apply((plan, merged) => {
                (FusionCacheEntryOptions entry, string[] tags) = EntryOptions(region, merged);
                return (plan switch {
                    StoragePlan<TValue>.Registered { CacheKey: var cacheKey, Registration: var registration }
                        => CachedConditional<RegisteredEntry<TValue>, TValue>(
                            cacheKey, region, key, factory, merged, entry, tags,
                            static held => held.Value,
                            value => new RegisteredEntry<TValue>(registration.Identity, value)),
                    StoragePlan<TValue>.Direct { CacheKey: var cacheKey }
                        => CachedConditional<TValue, TValue>(
                            cacheKey, region, key, factory, merged, entry, tags,
                            static value => value,
                            static value => value),
                    StoragePlan<TValue>.Encoded { CacheKey: var cacheKey, Codec: var stated }
                        => CachedConditional<EncodedBytes, TValue>(
                            cacheKey, region, key, factory, merged, entry, tags,
                            stated.Decode,
                            stated.Encode),
                }).Map(IO.pure);
            })
            .As();

    private IO<TValue> CachedConditional<TStored, TValue>(
        string cacheKey,
        string region,
        string logicalKey,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory,
        Option<CacheEntryPolicy> mergedPolicy,
        FusionCacheEntryOptions entry,
        string[] tags,
        Func<TStored, Fin<TValue>> unwrap,
        Func<TValue, Fin<TStored>> wrap)
        => IO.liftVAsync(env => tiered.Cache.GetOrSetAsync<TStored>(
                cacheKey,
                async (ctx, token) => {
                    Option<TValue> staleValue = ctx.HasStaleValue ? unwrap(ctx.StaleValue.Value).ToOption() : None;
                    CacheValidator validator = staleValue.IsSome
                        ? new CacheValidator(
                            ETag: string.IsNullOrWhiteSpace(ctx.ETag) ? None : Some(ctx.ETag),
                            LastModified: ctx.LastModified is { } modified ? Some(Instant.FromDateTimeOffset(modified)) : None)
                        : new CacheValidator();
                    Seq<string> staleTags = staleValue.IsSome && ctx.StaleTags is { Length: > 0 } existing
                        ? toSeq(existing).Map(tag => CacheTiers.Unscope(region, tag)).Strict()
                        : [];
                    CacheFillResult<TValue> result = await IO.lift(() => factory(new CacheFillContext<TValue>(staleValue, validator, staleTags)))
                        .Flatten()
                        .RunAsync(token)
                        .ConfigureAwait(false);
                    return result switch {
                        CacheFillResult<TValue>.NotModified { Policy: var adaptive } => ApplyNotModified(ctx, region, logicalKey, mergedPolicy, staleValue, adaptive),
                        CacheFillResult<TValue>.Modified { Value: var value, Validator: var nextValidator, Policy: var adaptive }
                            => ApplyModified(ctx, region, mergedPolicy, value, nextValidator, adaptive, wrap),
                    };
                },
                options: entry,
                tags: tags.Length > 0 ? tags : null,
                token: env.Token))
            .MapFail(ValkeyConnection.Faulted)
            .Bind(stored => IO.lift(unwrap(stored)));

    private TStored ApplyNotModified<TStored, TValue>(
        FusionCacheFactoryExecutionContext<TStored> ctx,
        string region,
        string logicalKey,
        Option<CacheEntryPolicy> mergedPolicy,
        Option<TValue> staleValue,
        Option<CacheEntryPolicy> adaptive) {
        if (!ctx.HasStaleValue || staleValue.IsNone) {
            _ = ctx.Options.SetFailSafe(isEnabled: false);
            throw Fault.Of(DataReason.Invalid, (Region: region, Key: logicalKey, Reason: "NotModified requires a readable stale value")).ToException();
        }

        string[]? updatedTags = ApplyAdaptive(ctx, region, mergedPolicy, adaptive);
        TStored retained = ctx.NotModified();
        if (updatedTags is not null)
            ctx.Tags = updatedTags;
        return retained;
    }

    private TStored ApplyModified<TStored, TValue>(
        FusionCacheFactoryExecutionContext<TStored> ctx,
        string region,
        Option<CacheEntryPolicy> mergedPolicy,
        TValue value,
        Option<CacheValidator> nextValidator,
        Option<CacheEntryPolicy> adaptive,
        Func<TValue, Fin<TStored>> wrap) {
        _ = UnwrapFactory(ctx, nextValidator.Traverse(static stated => stated.Validated()).As());
        string[]? updatedTags = ApplyAdaptive(ctx, region, mergedPolicy, adaptive);
        TStored stored = UnwrapFactory(ctx, wrap(value));
        string? etag = nextValidator.Bind(static stated => stated.ETag).ValueUnsafe();
        DateTimeOffset? lastModified = nextValidator.Bind(static stated => stated.LastModified).Map(static at => at.ToDateTimeOffset()).ToNullable();
        return ctx.Modified(stored, etag: etag, lastModified: lastModified, tags: updatedTags);
    }

    private string[]? ApplyAdaptive<TStored>(FusionCacheFactoryExecutionContext<TStored> ctx, string region, Option<CacheEntryPolicy> mergedPolicy, Option<CacheEntryPolicy> adaptive) {
        if (adaptive.IsNone)
            return null;
        Option<CacheEntryPolicy> combined = UnwrapFactory(ctx, CacheTiers.MergePolicy(mergedPolicy, adaptive, allowSize: tiered.Valkey.IsNone));
        _ = adaptive.Iter(stated => CacheTiers.ApplyPolicy(ctx.Options, stated));
        return adaptive.Exists(static stated => !stated.Tags.IsEmpty)
            ? combined.Map(stated => (string[])[.. stated.Tags.Map(tag => CacheTiers.Scoped(region, tag))]).ValueUnsafe()
            : null;
    }

    private static T UnwrapFactory<T, TStored>(FusionCacheFactoryExecutionContext<TStored> ctx, Fin<T> outcome)
        => outcome.IfFail(error => {
            _ = ctx.Options.SetFailSafe(isEnabled: false);
            throw error.ToException();
        });

    private Fin<IO<IO<Unit>>> ExecuteSet<TValue>(string region, string key, TValue value, Option<StoreCodec<TValue>> codec, Option<CacheEntryPolicy> policy)
        => (ResolvePlan(region, key, codec), CacheTiers.MergePolicy(tiered.DefaultPolicy, policy, allowSize: tiered.Valkey.IsNone))
            .Apply((plan, merged) => {
                (FusionCacheEntryOptions entry, string[] tags) = EntryOptions(region, merged);
                string[]? tagArg = tags.Length > 0 ? tags : null;
                return (plan switch {
                    StoragePlan<TValue>.Registered { CacheKey: var cacheKey, Registration: var registration }
                        => IO.liftVAsync(env => tiered.Cache.SetAsync(
                                cacheKey, new RegisteredEntry<TValue>(registration.Identity, value), options: entry, tags: tagArg, token: env.Token).ToUnit())
                            .MapFail(ValkeyConnection.Faulted),
                    StoragePlan<TValue>.Direct { CacheKey: var cacheKey }
                        => IO.liftVAsync(env => tiered.Cache.SetAsync(cacheKey, value, options: entry, tags: tagArg, token: env.Token).ToUnit())
                            .MapFail(ValkeyConnection.Faulted),
                    StoragePlan<TValue>.Encoded { CacheKey: var cacheKey, Codec: var stated }
                        => IO.lift(stated.Encode(value))
                            .Bind(bytes => IO.liftVAsync(env => tiered.Cache.SetAsync(cacheKey, bytes, options: entry, tags: tagArg, token: env.Token).ToUnit())
                                .MapFail(ValkeyConnection.Faulted)),
                }).Map(IO.pure);
            })
            .As();

    private closed record StoragePlan<TValue> {
        internal sealed record Registered(string CacheKey, RegisteredCodec<TValue> Registration) : StoragePlan<TValue>;

        internal sealed record Direct(string CacheKey) : StoragePlan<TValue>;

        internal sealed record Encoded(string CacheKey, StoreCodec<TValue> Codec) : StoragePlan<TValue>;
    }
}
