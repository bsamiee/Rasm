using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Storage.Caching;

// --- [TYPES] ---------------------------------------------------------------------------

internal abstract class CacheRegion : IAsyncDisposable {
    internal abstract IO<Unit> Remove<TKey>(TKey key, bool cancelRunning);
    internal abstract Fin<Unit> Retain<TKey>(Func<TKey, bool> keep, Instant at);
    internal abstract Fin<Unit> EvictTags(Seq<string> tags);

    public abstract ValueTask DisposeAsync();
}

internal sealed class CacheRegion<TKey, TValue> : CacheRegion where TKey : notnull {
    private closed class Entry(ImmutableArray<string> tags) {
        internal ImmutableArray<string> Tags { get; } = tags;
    }

    private sealed class Value(TValue item, Instant written, Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> fallback) : Entry(PolicyTags(policy)) {
        internal TValue Item { get; } = item;
        internal Option<NodaTime.Duration> Lifetime { get; } = policy.Bind(static configured => configured.Expiry) || fallback;

        internal bool Expired(Instant at) => Lifetime.Exists(span => at - written >= span);
    }

    private sealed class Fill(ImmutableArray<string> tags) : Entry(tags), IDisposable {
        internal CancellationTokenSource Producer { get; } = new();
        internal TaskCompletionSource<Fin<TValue>> Result { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal Value? Published { get; set; }
        internal TaskCompletionSource Finished { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal Task Cancellation { get; private set; } = Task.CompletedTask;
        internal int Waiters { get; set; }
        internal bool Settled { get; set; }

        internal Task CancelAsync() => Settled || Producer.IsCancellationRequested ? Cancellation : Cancellation = Producer.CancelAsync();

        public void Dispose() => Producer.Dispose();
    }

    private sealed class Expiry : IExpiryCalculator<TKey, Value> {
        private static readonly TimeSpan s_horizon = Horizon(BitFaster.Caching.Duration.SinceEpoch(), TimeSpan.MaxValue / 2);
        private static readonly NodaTime.Duration s_maximum = NodaTime.Duration.FromTimeSpan(s_horizon);

        public BitFaster.Caching.Duration GetExpireAfterCreate(TKey key, Value value)
            => BitFaster.Caching.Duration.FromTimeSpan(value.Lifetime.Map(static span => NodaTime.Duration.Min(span, s_maximum).ToTimeSpan()).IfNone(s_horizon));

        public BitFaster.Caching.Duration GetExpireAfterRead(TKey key, Value value, BitFaster.Caching.Duration current) => current;
        public BitFaster.Caching.Duration GetExpireAfterUpdate(TKey key, Value value, BitFaster.Caching.Duration current) => GetExpireAfterCreate(key, value);

        private static TimeSpan Horizon(BitFaster.Caching.Duration epoch, TimeSpan span)
            => epoch + BitFaster.Caching.Duration.FromTimeSpan(span) > epoch ? span : Horizon(epoch, span / 2);
    }

    private readonly Lock _gate = new();
    private readonly string _name;
    private readonly ICache<TKey, Value> _entries;
    private readonly Dictionary<TKey, Fill> _pending = [];
    private readonly Dictionary<string, Dictionary<TKey, Entry>> _tags = [with(StringComparer.Ordinal)];
    private readonly System.Collections.Generic.HashSet<Fill> _active = [];
    private Task? _closing;

    internal CacheRegion(string name, ICapacityPartition capacity) {
        _name = name;
        _entries = new ConcurrentLruBuilder<TKey, Value>().WithCapacity(capacity).WithExpireAfter(new Expiry()).WithMetrics().Build();
        ICacheEvents<TKey, Value> events = _entries.Events.Value ?? throw new InvalidOperationException(nameof(_entries.Events));
        events.ItemRemoved += (_, item) => Untrack(item.Key, item.Value);
        events.ItemUpdated += (_, item) => Untrack(item.Key, item.OldValue);
    }

    private bool Owns(TKey key, Fill fill) => _pending.TryGetValue(key, out Fill? held) && ReferenceEquals(held, fill);

    private bool Detach(TKey key) {
        if (!_pending.TryGetValue(key, out Fill? held))
            return false;

        Untrack(key, held);
        return _pending.Remove(key);
    }

    private Value? Found(TKey key, Instant at)
        => _entries.TryGet(key, out Value? found) && found.Expired(at)
            ? ignore(_entries.TryRemove(KeyValuePair.Create(key, found))).Return(static () => (Value?)null)
            : found;

    private void Publish(TKey key, Value entry) {
        Track(key, entry);
        _entries.AddOrUpdate(key, entry);
    }

    private void Track(TKey key, Entry entry) {
        foreach (string tag in entry.Tags) {
            Dictionary<TKey, Entry> keyed = _tags.TryGetValue(tag, out Dictionary<TKey, Entry>? found) ? found : _tags[tag] = [];
            keyed[key] = entry;
        }
    }

    private void Untrack(TKey key, Entry? entry) {
        foreach (string tag in entry?.Tags ?? [])
            _ = _tags.TryGetValue(tag, out Dictionary<TKey, Entry>? members) && members.TryGetValue(key, out Entry? indexed)
                && ReferenceEquals(indexed, entry) && members.Remove(key) && members.Count is 0 && _tags.Remove(tag);
    }

    private static ImmutableArray<string> PolicyTags(Option<CacheEntryPolicy> policy)
        => [.. policy.ToSeq().Bind(static configured => configured.Tags).Distinct(StringComparer.Ordinal)];

    // --- [ACCESS]

    internal IO<Option<(TValue Value, bool Stale)>> Lookup(TKey key, IO<Instant> now)
        => now.Map(at => {
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_closing is not null, this);
                return Found(key, at) is { } held ? Some((Value: held.Item, Stale: false)) : None;
            }
        });

    internal IO<Unit> Set(TKey key, TValue value, IO<Instant> now, Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry)
        => now.Map(at => {
            Value entry = new(value, at, policy, defaultExpiry);
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_closing is not null, this);
                _ = Detach(key);
                Publish(key, entry);
                return unit;
            }
        });

    internal IO<TValue> GetOrAdd(TKey key, Func<IO<(TValue Value, Option<CacheEntryPolicy> Policy)>> factory, IO<Instant> now,
        Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry)
        => IO.liftVAsync(async env => {
            Instant at = await now.RunAsync(env).ConfigureAwait(false);
            env.Token.ThrowIfCancellationRequested();
            (Entry Entry, bool Start) claim;
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_closing is not null, this);
                claim = Found(key, at) is { } found ? (found, false)
                    : _pending.TryGetValue(key, out Fill? waiting) ? (waiting, false)
                    : (Claim(key, policy), true);
                _ = claim.Entry is Fill fill ? ++fill.Waiters : 0;
            }

            return claim.Entry switch {
                Value held => held.Item,
                Fill fill => await WaitAsync(fill, claim.Start).ConfigureAwait(false),
            };

            async Task<TValue> WaitAsync(Fill fill, bool start) {
                SynchronizationContext? context = env.SyncContext;
                _ = start ? Task.Run(() => ProduceAsync(key, fill, factory, now, policy, defaultExpiry, context), CancellationToken.None) : Task.CompletedTask;
                try {
                    return (await fill.Result.Task.WaitAsync(env.Token).ConfigureAwait(false)).ThrowIfFail();
                } finally {
                    Depart(key, fill);
                }
            }
        });

    private Fill Claim(TKey key, Option<CacheEntryPolicy> policy) {
        Fill fill = new(PolicyTags(policy));
        _pending.Add(key, fill);
        _ = _active.Add(fill);
        Track(key, fill);
        return fill;
    }

    private async Task ProduceAsync(TKey key, Fill fill, Func<IO<(TValue Value, Option<CacheEntryPolicy> Policy)>> factory, IO<Instant> now,
        Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry, SynchronizationContext? context) {
        CancellationToken token = fill.Producer.Token;
        try {
            Fin<Value> outcome = await IO.liftVAsync(async () => {
                using EnvIO producer = EnvIO.New(token: token, source: fill.Producer, syncContext: context);
                return await (from result in IO.lift(factory).Flatten().Bracket()
                              from at in now
                              select new Value(result.Value, at, result.Policy || policy, defaultExpiry)).RunAsync(producer).ConfigureAwait(false);
            }).RunSafeAsync().ConfigureAwait(false);

            Fin<Unit> publication = await IO.lift(() => {
                lock (_gate) {
                    fill.Settled = true;
                    if (Owns(key, fill)) {
                        _ = Detach(key);
                        if (!token.IsCancellationRequested && outcome is Fin<Value>.Succ(var entry)) {
                            fill.Published = entry;
                            Publish(key, entry);
                        }
                    }

                    return unit;
                }
            }).RunSafeAsync().ConfigureAwait(false);

            Task cancellation = fill.Cancellation;
            await cancellation.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            Fin<Unit> callbacks = cancellation.Exception is { } failed ? Error.New(failed) : unit;
            Fin<TValue> result = (outcome, publication, callbacks).Apply(static (entry, _, _) => entry.Item).As();
            _ = token.IsCancellationRequested && result.Match(Succ: static _ => true, Fail: StorageReason.IsCancelled)
                ? fill.Result.TrySetCanceled(token)
                : fill.Result.TrySetResult(result);
        } finally {
            lock (_gate) {
                _ = _active.Remove(fill);
                fill.Dispose();
                fill.Finished.SetResult();
            }
        }
    }

    private void Depart(TKey key, Fill fill) {
        lock (_gate) {
            if (--fill.Waiters is 0 && !fill.Settled) {
                _ = Owns(key, fill) && Detach(key);
                _ = fill.CancelAsync();
            }
        }
    }

    // --- [EVICTION]

    internal override IO<Unit> Remove<TOther>(TOther key, bool cancelRunning)
        => key is TKey typed
            ? IO.liftAsync(() => RemoveAsync(typed, cancelRunning).ToUnit())
            : IO.fail<Unit>(Fault.Of(StorageReason.Invalid, (Region: _name, Key: typeof(TOther), Held: typeof(TKey))));

    private Task RemoveAsync(TKey key, bool cancelRunning) {
        lock (_gate) {
            Task cancellation = cancelRunning && _pending.TryGetValue(key, out Fill? fill) ? fill.CancelAsync() : Task.CompletedTask;
            _ = Detach(key);
            _ = _entries.TryRemove(key);
            return cancellation;
        }
    }

    internal override Fin<Unit> Retain<TOther>(Func<TOther, bool> keep, Instant at)
        => keep is Func<TKey, bool> typed
            ? Remove(Snapshot().Filter(pair => (pair.Value is Value held && held.Expired(at)) || !typed(pair.Key)).Strict())
            : Fault.Of(StorageReason.Invalid, (Region: _name, Key: typeof(TOther), Held: typeof(TKey)));

    private Seq<KeyValuePair<TKey, Entry>> Snapshot() {
        lock (_gate)
            return toSeq(_entries.Select(static pair => KeyValuePair.Create(pair.Key, (Entry)pair.Value))
                .Concat(_pending.Select(static pair => KeyValuePair.Create(pair.Key, (Entry)pair.Value)))).Strict();
    }

    private Unit Remove(Seq<KeyValuePair<TKey, Entry>> entries) {
        lock (_gate)
            return entries.Iter(pair => ignore(pair.Value switch {
                Fill { Published: { } published } => _entries.TryRemove(KeyValuePair.Create(pair.Key, published)),
                Fill fill => Owns(pair.Key, fill) && Detach(pair.Key),
                Value value => _entries.TryRemove(KeyValuePair.Create(pair.Key, value)),
            }));
    }

    internal override Fin<Unit> EvictTags(Seq<string> tags) {
        lock (_gate)
            return Remove(toSeq(tags.AsEnumerable()
                .SelectMany(tag => _tags.TryGetValue(tag, out Dictionary<TKey, Entry>? members) ? members : [])
                .Distinct()).Strict());
    }

    // --- [CLEANUP]

    public override ValueTask DisposeAsync() {
        lock (_gate)
            return new(_closing ??= CloseAsync());
    }

    private Task CloseAsync() {
        Seq<Fill> pending = toSeq(_active).Strict();
        _pending.Clear();
        _entries.Clear();
        _tags.Clear();
        return Task.WhenAll(pending.SelectMany(static fill => new[] { fill.CancelAsync(), fill.Finished.Task }));
    }
}
