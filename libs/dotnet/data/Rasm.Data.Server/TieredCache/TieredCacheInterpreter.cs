using NodaTime;
using Rasm.Data.Server.Valkey;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Data.Server.TieredCache;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TieredCacheInterpreter(IO<Instant> now, CacheTiers tiered, Option<Func<ValueTask>> release = default)
    : StoreInterpreter(now) {
    internal const StoreCapabilities ValkeyCapabilities =
        StoreCapabilities.Batch | StoreCapabilities.Cache | StoreCapabilities.Watch | StoreCapabilities.ReadyWatch | StoreCapabilities.Publish;

    protected override StoreCapabilities Capabilities => tiered.Valkey.IsSome ? ValkeyCapabilities : StoreCapabilities.Cache;

    public override async ValueTask DisposeAsync() {
        await release.Match(Some: static dispose => dispose(), None: static () => ValueTask.CompletedTask).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy) {
        string scoped = CacheTiers.Scoped(region, key);
        string[] tags = [.. (policy.ToSeq() + tiered.DefaultPolicy.ToSeq()).Bind(static entry => entry.Tags).Distinct().Map(tag => CacheTiers.Scoped(region, tag))];
        FusionCacheEntryOptions entry = policy.Fold(tiered.Cache.DefaultEntryOptions, CacheTiers.Entry);

        IO<TResult> Cached<TResult>(Func<IO<TResult>> create)
            => IO.liftVAsync(env => tiered.Cache.GetOrSetAsync<TResult>(
                    scoped,
                    (_, token) => create().RunAsync(token).AsTask(),
                    options: entry,
                    tags: tags.Length > 0 ? tags : null,
                    token: env.Token))
                .MapFail(ValkeyConnection.Faulted);

        return Fault
            .Unless(tiered.Valkey.IsSome || !tiered.Cache.HasDistributedCache || codec.Kind == CodecKind.Json,
                DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Codec: codec.Kind))
            .Map(_ => (tiered.Valkey.IsSome
                    ? Cached(() => factory().Bind(value => IO.lift(codec.Encode(value)))).Bind(bytes => IO.lift(codec.Decode(bytes)))
                    : Cached(factory))
                .Map(IO.pure));
    }

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Evicted(CacheTiers.Scoped(region, key), (name, token) => tiered.Cache.RemoveAsync(name, token: token));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Evicted(CacheTiers.Scoped(region, tag), (name, token) => tiered.Cache.RemoveByTagAsync(name, token: token));

    private static IO<IO<Unit>> Evicted(string name, Func<string, CancellationToken, ValueTask> remove)
        => IO.pure(IO.liftVAsync(env => remove(name, env.Token).ToUnit()).MapFail(ValkeyConnection.Faulted));

    protected override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => tiered.Valkey.Match(Some: connection => connection.OpenWatch(Now, channel, prefix), None: () => base.OpenWatch(channel, prefix));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => tiered.Valkey.Match(
            Some: connection => IO.pure(ValkeyConnection.Publish(connection.Database, channel, message).Flatten()),
            None: () => base.Publish(channel, message));
}
