using NodaTime;
using Rasm.Databases.Valkey;
using Rasm.Storage.Caching;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Databases.TieredCache;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class TieredCacheInterpreter(
    IO<Instant> now,
    CacheTiers tiered,
    Option<Func<ValueTask>> release = default,
    Option<CommandScope.Batch> batch = default) : StoreInterpreter(now) {
    private abstract class Entry<TValue> {
        internal abstract IO<Option<(TValue Value, bool Stale)>> Lookup(bool allowStale);
        internal abstract IO<TValue> Fill(Func<Option<Cached<TValue>>, IO<Cached<TValue>>> factory, Option<CacheEntryPolicy> policy);
        internal abstract IO<Unit> Set(TValue value, Option<CacheEntryPolicy> policy);
    }

    private sealed class Entry<TValue, TStored>(
        CacheTiers tiers,
        string region,
        string logicalKey,
        string storageKey,
        Func<TValue, Fin<TStored>> encode,
        Func<TStored, Fin<TValue>> decode) : Entry<TValue> {
        internal override IO<Option<(TValue Value, bool Stale)>> Lookup(bool allowStale)
            => Read(tiers.FreshLookupOptions, stale: false).Bind(found => found.IsNone && allowStale ? Read(tiers.StaleLookupOptions, stale: true) : IO.pure(found));

        internal override IO<Unit> Set(TValue value, Option<CacheEntryPolicy> policy)
            => IO.lift(encode(value)).Bind(stored => IO.liftVAsync(env => tiers.Cache.SetAsync(
                    storageKey, stored, options: Options(policy), tags: Tags(policy), token: env.Token).ToUnit())
                .MapFail(ValkeyConnection.Faulted));

        internal override IO<TValue> Fill(Func<Option<Cached<TValue>>, IO<Cached<TValue>>> factory, Option<CacheEntryPolicy> policy) {
            return IO.liftVAsync(env => tiers.Cache.GetOrSetAsync<TStored>(
                    storageKey, BuildAsync, options: Options(policy), tags: Tags(policy), token: env.Token))
                .MapFail(ValkeyConnection.Faulted)
                .Bind(stored => IO.lift(decode(stored)));

            async Task<TStored> BuildAsync(FusionCacheFactoryExecutionContext<TStored> context, CancellationToken token) {
                Option<Cached<TValue>> stale = (context.HasStaleValue ? decode(context.StaleValue.Value).ToOption() : None).Map(value => new Cached<TValue>(
                    value,
                    ETag: Optional(context.ETag).Filter(static etag => !string.IsNullOrWhiteSpace(etag)),
                    LastModified: Optional(context.LastModified).Map(Instant.FromDateTimeOffset),
                    Policy: context.StaleTags is { Length: > 0 } previous
                        ? Some(new CacheEntryPolicy(Tags: toSeq(previous).Map(tag => CacheTiers.Unscope(region, tag)).Strict()))
                        : None));
                return Store(context, policy, await factory(stale).RunAsync(token).ConfigureAwait(false));
            }
        }

        private IO<Option<(TValue Value, bool Stale)>> Read(FusionCacheEntryOptions options, bool stale)
            => IO.liftVAsync(env => tiers.Cache.TryGetAsync<TStored>(storageKey, options: options, token: env.Token)).MapFail(ValkeyConnection.Faulted)
                .Bind(found => found.HasValue ? IO.lift(decode(found.Value).Map(value => Some((Value: value, Stale: stale)))) : IO.pure(Option<(TValue Value, bool Stale)>.None));

        private FusionCacheEntryOptions Options(Option<CacheEntryPolicy> policy) => policy.Fold(tiers.Cache.DefaultEntryOptions, CacheTiers.Entry);

        private string[]? Tags(Option<CacheEntryPolicy> policy)
            => policy.Filter(static entry => !entry.Tags.IsEmpty)
                .Map<string[]>(entry => [.. entry.Tags.Map(tag => CacheTiers.Scoped(region, tag))]).ValueUnsafe();

        private TStored Store(FusionCacheFactoryExecutionContext<TStored> context, Option<CacheEntryPolicy> policy, Cached<TValue> made) {
            _ = Required(context, Fault.Unless(made.ETag.ForAll(static tag => !string.IsNullOrWhiteSpace(tag)), StorageReason.Invalid, (Region: region, Key: logicalKey, made.ETag)));
            string[]? tags = Adjust(context, policy, made.Policy);
            return context.Modified(
                Required(context, encode(made.Value)),
                etag: made.ETag.ValueUnsafe(),
                lastModified: made.LastModified.Map(static at => at.ToDateTimeOffset()).ToNullable(),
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

    internal const StoreCapabilities ValkeyCapabilities =
        StoreCapabilities.Batch | StoreCapabilities.Cache | StoreCapabilities.Watch | StoreCapabilities.Publish;

    protected override StoreCapabilities Capabilities => tiered.Valkey.IsSome ? ValkeyCapabilities : StoreCapabilities.Cache;

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => batch.IsSome
            ? IO.fail<TResult>(Fault.Of(StorageReason.Invalid, (Engine: typeof(TieredCacheInterpreter), Scope: scope)))
            : scope switch {
                Scope.Batch => tiered.Valkey.Match(
                    Some: connection => connection.RunBatch(pending => plan(new TieredCacheInterpreter(Now, tiered, batch: Some(pending)))),
                    None: () => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Scope: scope)))),
                Scope.WriteTransaction or Scope.ReadTransaction => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Scope: scope))),
            };

    // --- [CACHE]

    protected override Fin<Execution<Option<(TValue Value, bool Stale)>>> LookupCache<TKey, TValue>(CacheEntry<TKey, TValue> entry, bool allowStale)
        => Resolve(entry).Map(bound => Execution.Direct(bound.Lookup(allowStale)));

    protected override Fin<Execution<TValue>> GetOrAddCache<TKey, TValue>(
        CacheEntry<TKey, TValue> entry, Func<Option<Cached<TValue>>, IO<Cached<TValue>>> factory, Option<CacheEntryPolicy> policy)
        => Execute(entry, policy, (bound, merged) => bound.Fill(factory, merged));

    protected override Fin<Execution<Unit>> SetCache<TKey, TValue>(CacheEntry<TKey, TValue> entry, TValue value, Option<CacheEntryPolicy> policy)
        => Execute(entry, policy, (bound, merged) => bound.Set(value, merged));

    protected override Fin<Execution<Unit>> RemoveCache<TKey>(string region, TKey key, CacheRemoval mode)
        => CacheKey(region, key).Bind(text => Fault.Unless(
                mode is CacheRemoval.Evict || (mode is CacheRemoval.Expire && tiered.Valkey.IsNone),
                StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Mode: mode))
            .Map(_ => Execution.Direct(tiered.KeysForRemoval(region, text)
                .IterM(target => IO.liftVAsync(env => (mode is CacheRemoval.Expire
                    ? tiered.Cache.ExpireAsync(target, token: env.Token)
                    : tiered.Cache.RemoveAsync(target, token: env.Token)).ToUnit()))
                .MapFail(ValkeyConnection.Faulted))));

    protected override Fin<Execution<Unit>> EvictTags(string region, Seq<string> tags)
        => Execution.Direct(when(!tags.IsEmpty, IO.liftVAsync(env => tiered.Cache.RemoveByTagAsync(
                tags.Map(tag => CacheTiers.Scoped(region, tag)), token: env.Token).ToUnit()))
            .As().MapFail(ValkeyConnection.Faulted));

    private static Fin<string> CacheKey<TKey>(string region, TKey key)
        => key is string text ? text : Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Key: typeof(TKey)));

    private Fin<Execution<TResult>> Execute<TKey, TValue, TResult>(CacheEntry<TKey, TValue> entry, Option<CacheEntryPolicy> policy,
        Func<Entry<TValue>, Option<CacheEntryPolicy>, IO<TResult>> operation) where TKey : notnull
        => (Resolve(entry), CacheTiers.MergePolicy(tiered.DefaultPolicy, policy, allowSize: tiered.Valkey.IsNone))
            .Apply((bound, merged) => Execution.Direct(operation(bound, merged)))
            .As();

    private Fin<Entry<TValue>> Resolve<TKey, TValue>(CacheEntry<TKey, TValue> entry) where TKey : notnull
        => CacheKey(entry.Region, entry.Key).Bind(key => Resolve(entry.Region, key, entry.Codec, entry.WireIdentity));

    private Fin<Entry<TValue>> Resolve<TValue>(string region, string key, Option<StoreCodec<TValue>> codec, Option<string> wireIdentity) {
        string scoped = CacheTiers.Scoped(region, key);
        return tiered.Valkey.IsSome
            ? wireIdentity.IsNone ? codec.Match(Some: stated => Encoded(scoped, stated), None: MissingCodec) : MissingCodec()
            : tiered.FindCodec<TValue>(region).Match(
                Some: registration => wireIdentity.ForAll(identity => string.Equals(identity, registration.Identity, StringComparison.Ordinal))
                    && codec.ForAll(stated => Equals(stated, registration.Codec))
                        ? Encoded(CacheTiers.RegisteredKey(region, registration.Identity, key), registration.Codec)
                        : Fault.Of(StorageReason.Invalid, (Region: region, Expected: registration.Identity, Supplied: wireIdentity)),
                None: () => wireIdentity.IsSome ? MissingCodec() : codec.Match(
                    Some: stated => tiered.AcceptsUnregistered(stated.Kind)
                        ? Encoded(CacheTiers.AdHocKey(region, stated.Kind, key), stated)
                        : Fault.Of(StorageReason.Unsupported, (Region: region, Codec: stated.Kind)),
                    None: () => tiered.Cache.HasDistributedCache ? MissingCodec() : Direct()));

        Entry<TValue> Direct() => new Entry<TValue, TValue>(tiered, region, key, scoped, static value => value, static value => value);

        Entry<TValue> Encoded(string target, StoreCodec<TValue> stated)
            => new Entry<TValue, EncodedBytes>(tiered, region, key, target, stated.Encode, stated.Decode);

        Fin<Entry<TValue>> MissingCodec() => Fault.Of(StorageReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Value: typeof(TValue)));
    }

    // --- [NOTICES]

    protected override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => tiered.Valkey.Match(Some: connection => connection.OpenWatch(Now, channel, prefix), None: () => base.OpenWatch(channel, prefix));

    protected override Fin<Execution<Option<long>>> Publish(string channel, string message)
        => tiered.Valkey.Match(
            Some: connection => batch.Match(
                Some: pending => connection.Publish(pending, channel, message),
                None: () => connection.Publish(new CommandScope.Direct(connection.Database), channel, message)),
            None: () => base.Publish(channel, message));

    // --- [CLEANUP]

    public override async ValueTask DisposeAsync() {
        await release.Match(Some: static dispose => dispose(), None: static () => ValueTask.CompletedTask).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }
}
