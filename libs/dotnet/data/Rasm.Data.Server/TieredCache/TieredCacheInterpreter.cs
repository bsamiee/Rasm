using NodaTime;
using Rasm.Data.Server.Valkey;
using ZiggyCreatures.Caching.Fusion;

namespace Rasm.Data.Server.TieredCache;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TieredCacheInterpreter(IO<Instant> now, CacheTiers tiered, Option<Func<ValueTask>> release = default, Option<CommandScope.Batch> batch = default)
    : StoreInterpreter(now) {
    protected override StoreCapabilities Capabilities
        => tiered.Valkey.IsSome
            ? StoreCapabilities.Batch | StoreCapabilities.Cache | StoreCapabilities.Watch | StoreCapabilities.Publish
            : StoreCapabilities.Cache;

    public override async ValueTask DisposeAsync() {
        await release.Match(Some: static dispose => dispose(), None: static () => ValueTask.CompletedTask).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => batch.IsSome
            ? IO.fail<TResult>(Fault.Of(DataReason.Invalid, (Engine: typeof(TieredCacheInterpreter), Scope: scope)))
            : tiered.Valkey.Filter(_ => scope is Scope.Batch).Match(
                Some: connection => connection.RunBatch(pending => plan(new TieredCacheInterpreter(Now, tiered, batch: pending))),
                None: () => base.RunScope(scope, plan));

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

        return (tiered.Valkey.IsSome, tiered.Cache.HasDistributedCache) switch {
            (true, _) => Cached(() => factory().Bind(value => IO.lift(codec.Encode(value))))
                .Bind(bytes => IO.lift(codec.Decode(bytes)))
                .Map(static value => IO.pure(value)),
            (false, true) => codec switch {
                StoreCodec<TValue>.Json => Cached(factory).Map(static value => IO.pure(value)),
                StoreCodec<TValue>.MsgPack or StoreCodec<TValue>.Cbor => Fault.Of(DataReason.Unsupported, (Engine: typeof(TieredCacheInterpreter), Region: region, Codec: codec.Kind)),
            },
            (false, false) => Cached(factory).Map(static value => IO.pure(value)),
        };
    }

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key)
        => Evicted(CacheTiers.Scoped(region, key), (name, token) => tiered.Cache.RemoveAsync(name, token: token));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => Evicted(CacheTiers.Scoped(region, tag), (name, token) => tiered.Cache.RemoveByTagAsync(name, token: token));

    private IO<IO<Unit>> Evicted(string name, Func<string, CancellationToken, ValueTask> remove) {
        IO<Unit> evict = IO.liftVAsync(env => remove(name, env.Token).ToUnit()).MapFail(ValkeyConnection.Faulted);
        return batch.Match(
            Some: pending => pending.Completions.SwapIO(tasks => tasks.Add(evict)).Map(static _ => IO.pure(unit)),
            None: () => evict.Map(static done => IO.pure(done)));
    }

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => tiered.Valkey.Match(Some: connection => connection.Watch(Now, channel, prefix), None: () => base.Watch(channel, prefix));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => tiered.Valkey.Match<Fin<IO<IO<Option<long>>>>>(
            Some: connection => ValkeyConnection.Publish(batch.Map(static held => held.Target).IfNone(connection.Database), channel, message),
            None: () => base.Publish(channel, message));
}
