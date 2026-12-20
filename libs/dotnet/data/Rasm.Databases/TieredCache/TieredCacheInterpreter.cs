using NodaTime;
using Rasm.Databases.Valkey;
using Rasm.Storage.Caching;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Databases.TieredCache;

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
            ? IO.fail<TResult>(Fault.Of(StorageReason.Invalid, (Engine: typeof(TieredCacheInterpreter), Scope: scope)))
            : scope switch {
                Scope.Batch => tiered.Valkey.Match(
                    Some: connection => connection.RunBatch(pending => plan(new TieredCacheInterpreter(Now, tiered, batch: Some(pending)))),
                    None: () => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Scope: scope)))),
                Scope.WriteTransaction or Scope.ReadTransaction => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Scope: scope))),
            };

    // --- [CACHE]

    protected override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TKey, TValue>(string region, TKey key, bool allowStale)
        => CacheKey(region, key).Bind(text => Resolve<TValue>(region, text, None).Map(entry => entry.Lookup(allowStale).Map(IO.pure)));

    protected override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TValue>(string region, string key, StoreCodec<TValue> codec, bool allowStale)
        => Resolve(region, key, Some(codec)).Map(entry => entry.Lookup(allowStale).Map(IO.pure));

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy)
        => GetOrAddConditional<TKey, TValue>(region, key, _ => factory().Map<CacheFillResult<TValue>>(static value => new CacheFillResult<TValue>.Modified(value)), policy);

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy)
        => GetOrAddConditional(region, key, _ => factory().Map<CacheFillResult<TValue>>(static value => new CacheFillResult<TValue>.Modified(value)), codec, policy);

    protected override Fin<IO<IO<TValue>>> GetOrAddConditional<TKey, TValue>(string region, TKey key,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy)
        => CacheKey(region, key).Bind(text => Execute<TValue, TValue>(region, text, None, policy, (entry, merged) => entry.Fill(factory, merged)));

    protected override Fin<IO<IO<TValue>>> GetOrAddConditional<TValue>(string region, string key,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => Execute(region, key, Some(codec), policy, (entry, merged) => entry.Fill(factory, merged));

    protected override Fin<IO<IO<Unit>>> SetCache<TKey, TValue>(string region, TKey key, TValue value, Option<CacheEntryPolicy> policy)
        => CacheKey(region, key).Bind(text => Execute<TValue, Unit>(region, text, None, policy, (entry, merged) => entry.Set(value, merged)));

    protected override Fin<IO<IO<Unit>>> SetCache<TValue>(string region, string key, TValue value, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => Execute(region, key, Some(codec), policy, (entry, merged) => entry.Set(value, merged));

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => RemoveCacheKey(region, key, CacheRemoval.Evict);

    protected override Fin<IO<IO<Unit>>> RemoveCacheKey(string region, string key, CacheRemoval mode)
        => Fault.Unless(mode is not CacheRemoval.Expire || tiered.Valkey.IsNone, StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Mode: mode))
            .Map(_ => tiered.KeysForRemoval(region, key).IterM(target => IO.liftVAsync(env => (mode switch {
                CacheRemoval.Expire => tiered.Cache.ExpireAsync(target, token: env.Token),
                CacheRemoval.Evict or CacheRemoval.Remove => tiered.Cache.RemoveAsync(target, token: env.Token),
            }).ToUnit())).MapFail(ValkeyConnection.Faulted).Map(IO.pure));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => EvictTags(region, [tag]);

    protected override Fin<IO<IO<Unit>>> EvictTags(string region, Seq<string> tags)
        => when(!tags.IsEmpty, IO.liftVAsync(env => tiered.Cache.RemoveByTagAsync(
                tags.Map(tag => CacheTiers.Scoped(region, tag)).AsEnumerable(), token: env.Token).ToUnit()))
            .As()
            .MapFail(ValkeyConnection.Faulted)
            .Map(IO.pure);

    private static Fin<string> CacheKey<TKey>(string region, TKey key)
        => key is string text ? text : Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Key: typeof(TKey)));

    private Fin<IO<IO<TResult>>> Execute<TValue, TResult>(string region, string key, Option<StoreCodec<TValue>> codec, Option<CacheEntryPolicy> policy,
        Func<Entry<TValue>, Option<CacheEntryPolicy>, IO<TResult>> operation)
        => (Resolve(region, key, codec), CacheTiers.MergePolicy(tiered.DefaultPolicy, policy, allowSize: tiered.Valkey.IsNone))
            .Apply((entry, merged) => operation(entry, merged).Map(IO.pure))
            .As();

    // --- [NOTICES]

    protected override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => tiered.Valkey.Match(Some: connection => connection.OpenWatch(Now, channel, prefix), None: () => base.OpenWatch(channel, prefix));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => tiered.Valkey.Match(
            Some: connection => batch.Match(
                Some: pending => connection.Publish(pending.Pending, channel, message),
                None: () => connection.Publish(connection.Database, channel, message)),
            None: () => base.Publish(channel, message));

    // --- [STORAGE]

    private Fin<Entry<TValue>> Resolve<TValue>(string region, string key, Option<StoreCodec<TValue>> codec) {
        string scoped = CacheTiers.Scoped(region, key);
        return tiered.Valkey.IsSome
            ? codec.Match(Some: stated => Encoded(scoped, stated), None: MissingCodec)
            : tiered.FindCodec<TValue>(region).Match(
                Some: registration => codec.ForAll(stated => stated.Kind == registration.Kind)
                    ? Encoded(CacheTiers.RegisteredKey(region, registration.Identity, key), codec.IfNone(registration.Codec))
                    : Fault.Of(StorageReason.Invalid, (Engine: typeof(TieredCacheInterpreter), Region: region, Expected: registration.Kind, Supplied: codec.Map(static stated => stated.Kind))),
                None: () => codec.Match(
                    Some: stated => tiered.AcceptsUnregistered(stated.Kind)
                        ? Encoded(CacheTiers.AdHocKey(region, stated.Kind, key), stated)
                        : Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Codec: stated.Kind)),
                    None: () => tiered.Cache.HasDistributedCache ? MissingCodec() : Direct()));

        Entry<TValue> Direct() => new Entry<TValue, TValue>(tiered, region, key, scoped, static value => value, static value => value);

        Entry<TValue> Encoded(string target, StoreCodec<TValue> stated)
            => new Entry<TValue, EncodedBytes>(tiered, region, key, target, stated.Encode, stated.Decode);

        Fin<Entry<TValue>> MissingCodec() => Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Value: typeof(TValue)));
    }

    private abstract class Entry<TValue> {
        internal abstract IO<CacheLookup<TValue>> Lookup(bool allowStale);

        internal abstract IO<TValue> Fill(Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy);

        internal abstract IO<Unit> Set(TValue value, Option<CacheEntryPolicy> policy);
    }

    private sealed class Entry<TValue, TStored>(
        CacheTiers tiers,
        string region,
        string logicalKey,
        string storageKey,
        Func<TValue, Fin<TStored>> encode,
        Func<TStored, Fin<TValue>> decode) : Entry<TValue> {
        internal override IO<CacheLookup<TValue>> Lookup(bool allowStale)
            => Read(tiers.FreshLookupOptions).Bind(found => (found.HasValue, allowStale) switch {
                (true, _) => IO.lift(decode(found.Value).Map<CacheLookup<TValue>>(static value => new CacheLookup<TValue>.Fresh(value))),
                (false, true) => Read(tiers.StaleLookupOptions).Bind(stale => stale.HasValue
                    ? IO.lift(decode(stale.Value).Map<CacheLookup<TValue>>(static value => new CacheLookup<TValue>.Stale(value)))
                    : IO.pure<CacheLookup<TValue>>(new CacheLookup<TValue>.Miss())),
                (false, false) => IO.pure<CacheLookup<TValue>>(new CacheLookup<TValue>.Miss()),
            });

        private IO<MaybeValue<TStored>> Read(FusionCacheEntryOptions options)
            => IO.liftVAsync(env => tiers.Cache.TryGetAsync<TStored>(storageKey, options: options, token: env.Token)).MapFail(ValkeyConnection.Faulted);

        internal override IO<Unit> Set(TValue value, Option<CacheEntryPolicy> policy)
            => IO.lift(encode(value)).Bind(stored => IO.liftVAsync(env => tiers.Cache.SetAsync(
                    storageKey, stored, options: Options(policy), tags: Tags(policy), token: env.Token).ToUnit())
                .MapFail(ValkeyConnection.Faulted));

        internal override IO<TValue> Fill(Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy) {
            return IO.liftVAsync(env => tiers.Cache.GetOrSetAsync<TStored>(
                    storageKey, BuildAsync, options: Options(policy), tags: Tags(policy), token: env.Token))
                .MapFail(ValkeyConnection.Faulted)
                .Bind(stored => IO.lift(decode(stored)));

            async Task<TStored> BuildAsync(FusionCacheFactoryExecutionContext<TStored> context, CancellationToken token) {
                Option<TValue> stale = context.HasStaleValue ? decode(context.StaleValue.Value).ToOption() : None;
                CacheValidator validator = stale.IsSome
                    ? new CacheValidator(
                        ETag: Optional(context.ETag).Filter(static etag => !string.IsNullOrWhiteSpace(etag)),
                        LastModified: Optional(context.LastModified).Map(Instant.FromDateTimeOffset))
                    : new CacheValidator();
                Seq<string> tags = stale.IsSome && context.StaleTags is { Length: > 0 } previous
                    ? toSeq(previous).Map(tag => CacheTiers.Unscope(region, tag)).Strict()
                    : [];
                CacheFillResult<TValue> result = await factory(new CacheFillContext<TValue>(stale, validator, tags)).RunAsync(token).ConfigureAwait(false);
                return result switch {
                    CacheFillResult<TValue>.NotModified { Policy: var adaptive } => Retain(context, stale, policy, adaptive),
                    CacheFillResult<TValue>.Modified { Value: var value, Validator: var replacement, Policy: var adaptive }
                        => Store(context, policy, value, replacement, adaptive),
                };
            }
        }

        private FusionCacheEntryOptions Options(Option<CacheEntryPolicy> policy) => policy.Fold(tiers.Cache.DefaultEntryOptions, CacheTiers.Entry);

        private string[]? Tags(Option<CacheEntryPolicy> policy)
            => policy.Filter(static entry => !entry.Tags.IsEmpty)
                .Map<string[]>(entry => [.. entry.Tags.Map(tag => CacheTiers.Scoped(region, tag))]).ValueUnsafe();

        private TStored Retain(FusionCacheFactoryExecutionContext<TStored> context, Option<TValue> stale, Option<CacheEntryPolicy> policy,
            Option<CacheEntryPolicy> adaptive) {
            _ = Required(context, Fault.Unless(stale.IsSome, StorageReason.Invalid, (Region: region, Key: logicalKey, Reason: "NotModified requires a readable stale value")));
            string[]? tags = Adjust(context, policy, adaptive);
            TStored retained = context.NotModified();
            _ = Optional(tags).Iter(held => context.Tags = held);
            return retained;
        }

        private TStored Store(FusionCacheFactoryExecutionContext<TStored> context, Option<CacheEntryPolicy> policy, TValue value,
            Option<CacheValidator> validator, Option<CacheEntryPolicy> adaptive) {
            _ = Required(context, validator.Traverse(static stated => stated.Validated()).As());
            string[]? tags = Adjust(context, policy, adaptive);
            TStored stored = Required(context, encode(value));
            return context.Modified(stored,
                etag: validator.Bind(static stated => stated.ETag).ValueUnsafe(),
                lastModified: validator.Bind(static stated => stated.LastModified).Map(static at => at.ToDateTimeOffset()).ToNullable(),
                tags: tags);
        }

        private string[]? Adjust(FusionCacheFactoryExecutionContext<TStored> context, Option<CacheEntryPolicy> policy, Option<CacheEntryPolicy> adaptive)
            => adaptive.Match(
                Some: stated => {
                    Option<CacheEntryPolicy> merged = Required(context, CacheTiers.MergePolicy(policy, adaptive, allowSize: tiers.Valkey.IsNone));
                    CacheTiers.ApplyPolicy(context.Options, stated);
                    return stated.Tags.IsEmpty ? null : Tags(merged);
                },
                None: static () => null);

        private static T Required<T>(FusionCacheFactoryExecutionContext<TStored> context, Fin<T> outcome)
            => outcome.IfFail(error => {
                _ = context.Options.SetFailSafe(isEnabled: false);
                throw error.ToException();
            });
    }
}
