using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Storage.Caching;

internal abstract class CacheRegion : IAsyncDisposable {
    internal abstract IO<Unit> Remove<TKey>(TKey key, bool cancelRunning);

    internal abstract Fin<Unit> Retain<TKey>(Func<TKey, bool> keep, Instant at);

    internal abstract Fin<Unit> EvictTags(Seq<string> tags);

    public abstract ValueTask DisposeAsync();
}

internal sealed class CacheRegion<TKey, TValue> : CacheRegion where TKey : notnull {
    private readonly Lock _gate = new();
    private readonly string _name;
    private readonly ICache<TKey, Entry> _entries;
    private readonly Dictionary<string, Dictionary<TKey, Entry>> _tags = [with(StringComparer.Ordinal)];
    private readonly System.Collections.Generic.HashSet<Fill> _active = [];
    private bool _closed;

    internal CacheRegion(string name, ICapacityPartition capacity) {
        _name = name;
        _entries = new ConcurrentLruBuilder<TKey, Entry>().WithCapacity(capacity).WithExpireAfter(new Expiry()).WithMetrics().Build();
        ICacheEvents<TKey, Entry> events = _entries.Events.Value ?? throw new InvalidOperationException(nameof(_entries.Events));
        events.ItemRemoved += (_, item) => Untrack(item.Key, item.Value);
        events.ItemUpdated += (_, item) => Untrack(item.Key, item.OldValue);
    }

    internal IO<CacheLookup<TValue>> Lookup(TKey key, IO<Instant> now)
        => now.Map<CacheLookup<TValue>>(at => Found(key, at) is Value held ? new CacheLookup<TValue>.Fresh(held.Item) : new CacheLookup<TValue>.Miss());

    internal IO<Unit> Set(TKey key, TValue value, IO<Instant> now, Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry)
        => now.Map(at => {
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_closed, this);
                Store(key, new Value(value, at, Lifetime(policy, defaultExpiry), Tags(policy)));
                return unit;
            }
        });

    internal IO<TValue> GetOrAdd(TKey key, Func<IO<TValue>> factory, IO<Instant> now, Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry)
        => IO.liftVAsync(async env => {
            Instant at = await now.RunAsync(env).ConfigureAwait(false);
            env.Token.ThrowIfCancellationRequested();
            (Entry Entry, bool Started) claim;
            lock (_gate) {
                claim = Found(key, at) is { } found ? (found, false) : (Added(), true);
                _ = claim.Entry is Fill joined ? ++joined.Waiters : 0;
            }

            return claim.Entry switch {
                Value held => held.Item,
                Fill joined => await AwaitAsync(key, joined, claim.Started, factory, now, env).ConfigureAwait(false),
            };

            Fill Added() {
                Fill fill = new(Lifetime(policy, defaultExpiry), Tags(policy));
                _ = _active.Add(fill);
                Store(key, fill);
                return fill;
            }
        });

    private async ValueTask<TValue> AwaitAsync(TKey key, Fill fill, bool start, Func<IO<TValue>> factory, IO<Instant> now, EnvIO env) {
        _ = start ? ProduceAsync(key, fill, factory, now, env.SyncContext) : Task.CompletedTask;
        try {
            return await fill.Result.Task.WaitAsync(env.Token).ConfigureAwait(false);
        } finally {
            await LeaveAsync(key, fill).ConfigureAwait(false);
        }
    }

    private async Task ProduceAsync(TKey key, Fill fill, Func<IO<TValue>> factory, IO<Instant> now, SynchronizationContext? context) {
        CancellationToken token = fill.Token;
        Fin<(TValue Item, Instant At)> outcome = await IO.liftVAsync(async () => {
            using EnvIO producer = EnvIO.New(token: token, syncContext: context);
            return await (from value in IO.lift(factory).Flatten()
                          from written in now
                          select (Item: value, At: written)).Bracket().RunAsync(producer).ConfigureAwait(false);
        }).Try().runFin.As().RunAsync(CancellationToken.None).ConfigureAwait(false);

        lock (_gate) {
            _ = _active.Remove(fill);
            _ = !_closed && _entries.TryGet(key, out Entry? current) && ReferenceEquals(current, fill)
                ? outcome.Match(
                    Succ: value => token.IsCancellationRequested ? Drop(key, fill) : StoreValue(value),
                    Fail: _ => Drop(key, fill))
                : unit;
        }

        try {
            _ = outcome.Match(
                Succ: value => token.IsCancellationRequested ? fill.Result.TrySetCanceled(token) : fill.Result.TrySetResult(value.Item),
                Fail: error => token.IsCancellationRequested && StorageReason.IsCancelled(error)
                    ? fill.Result.TrySetCanceled(token)
                    : fill.Result.TrySetException(error.ToException()));
        } finally {
            fill.Dispose();
        }

        Unit StoreValue((TValue Item, Instant At) value) {
            Store(key, new Value(value.Item, value.At, fill.Lifetime, fill.Tags));
            return unit;
        }
    }

    private Task LeaveAsync(TKey key, Fill fill) {
        lock (_gate)
            return --fill.Waiters is 0 && _active.Contains(fill) ? CancelAsync(key, fill) : Task.CompletedTask;
    }

    private Task CancelAsync(TKey key, Fill fill) {
        _ = Drop(key, fill);
        return fill.CancelAsync();
    }

    internal override IO<Unit> Remove<TOther>(TOther key, bool cancelRunning)
        => key is TKey typed
            ? IO.liftAsync(() => RemoveAsync(typed, cancelRunning).ToUnit())
            : IO.fail<Unit>(Fault.Of(StorageReason.Invalid, (Region: _name, Key: typeof(TOther), Held: typeof(TKey))));

    private Task RemoveAsync(TKey key, bool cancelRunning) {
        lock (_gate)
            return _entries.TryRemove(key, out Entry? removed) && removed is Fill fill && cancelRunning ? fill.CancelAsync() : Task.CompletedTask;
    }

    internal override Fin<Unit> Retain<TOther>(Func<TOther, bool> keep, Instant at) {
        Seq<KeyValuePair<TKey, Entry>> snapshot;
        lock (_gate)
            snapshot = toSeq(_entries).Strict();

        return keep is Func<TKey, bool> typed
            ? Remove(snapshot.Filter(pair => (pair.Value is Value value && value.Expired(at)) || !typed(pair.Key)).Strict())
            : Fault.Of(StorageReason.Invalid, (Region: _name, Key: typeof(TOther), Held: typeof(TKey)));
    }

    private Unit Remove(Seq<KeyValuePair<TKey, Entry>> entries) {
        lock (_gate)
            return entries.Iter(pair => ignore(_entries.TryRemove(pair)));
    }

    internal override Fin<Unit> EvictTags(Seq<string> tags) {
        lock (_gate)
            return toSeq(tags.AsEnumerable().SelectMany(tag => _tags.TryGetValue(tag, out Dictionary<TKey, Entry>? members) ? members : []))
                .Strict().Iter(pair => ignore(_entries.TryRemove(pair)));
    }

    public override ValueTask DisposeAsync() {
        lock (_gate) {
            _closed = true;
            _entries.Clear();
            return new(Task.WhenAll(_active.Select(static fill => fill.CancelAsync())));
        }
    }

    private Entry? Found(TKey key, Instant at) {
        lock (_gate) {
            ObjectDisposedException.ThrowIf(_closed, this);
            return _entries.TryGet(key, out Entry? found) && found is Value value && value.Expired(at)
                ? Drop(key, found).Return(static () => (Entry?)null)
                : found;
        }
    }

    private Unit Drop(TKey key, Entry entry) => ignore(_entries.TryRemove(KeyValuePair.Create(key, entry)));

    private void Store(TKey key, Entry entry) {
        _entries.AddOrUpdate(key, entry);
        foreach (string tag in entry.Tags) {
            Dictionary<TKey, Entry> keyed = _tags.TryGetValue(tag, out Dictionary<TKey, Entry>? found)
                ? found
                : _tags[tag] = [];
            keyed[key] = entry;
        }
    }

    private void Untrack(TKey key, Entry? entry) {
        foreach (string tag in entry?.Tags ?? []) {
            _ = _tags.TryGetValue(tag, out Dictionary<TKey, Entry>? members)
                && members.TryGetValue(key, out Entry? indexed) && ReferenceEquals(indexed, entry)
                && members.Remove(key) && members.Count is 0
                && _tags.Remove(tag);
        }
    }

    private static Option<NodaTime.Duration> Lifetime(Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> fallback)
        => policy.Bind(static configured => configured.Expiry) || fallback;

    private static ImmutableArray<string> Tags(Option<CacheEntryPolicy> policy)
        => [.. policy.ToSeq().Bind(static configured => configured.Tags).Distinct(StringComparer.Ordinal)];

    private closed class Entry(Option<NodaTime.Duration> lifetime, ImmutableArray<string> tags) {
        internal Option<NodaTime.Duration> Lifetime { get; } = lifetime;

        internal ImmutableArray<string> Tags { get; } = tags;
    }

    private sealed class Value(TValue item, Instant written, Option<NodaTime.Duration> expiry, ImmutableArray<string> tags) : Entry(expiry, tags) {
        internal TValue Item { get; } = item;

        internal bool Expired(Instant at) => Lifetime.Exists(span => at - written >= span);
    }

    private sealed class Fill(Option<NodaTime.Duration> expiry, ImmutableArray<string> tags) : Entry(expiry, tags), IDisposable {
        private readonly CancellationTokenSource _producer = new();
        private Task? _cancelled;
        private int _owners = 1;

        internal CancellationToken Token => _producer.Token;

        internal TaskCompletionSource<TValue> Result { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        internal int Waiters { get; set; }

        internal Task CancelAsync() => _cancelled ??= CancelOwnedAsync();

        private async Task CancelOwnedAsync() {
            _ = Interlocked.Increment(ref _owners);
            using (this)
                await _producer.CancelAsync().ConfigureAwait(false);
        }

        public void Dispose() => (Interlocked.Decrement(ref _owners) is 0 ? _producer : null)?.Dispose();
    }

    private sealed class Expiry : IExpiryCalculator<TKey, Entry> {
        private static readonly TimeSpan s_horizon = Horizon(BitFaster.Caching.Duration.SinceEpoch(), TimeSpan.MaxValue / 2);

        private static readonly NodaTime.Duration s_maximum = NodaTime.Duration.FromTimeSpan(s_horizon);

        private static TimeSpan Horizon(BitFaster.Caching.Duration epoch, TimeSpan span)
            => epoch + BitFaster.Caching.Duration.FromTimeSpan(span) > epoch ? span : Horizon(epoch, span / 2);

        public BitFaster.Caching.Duration GetExpireAfterCreate(TKey key, Entry value)
            => BitFaster.Caching.Duration.FromTimeSpan(value is Value ? value.Lifetime.Map(static span => NodaTime.Duration.Min(span, s_maximum).ToTimeSpan()).IfNone(s_horizon) : s_horizon);

        public BitFaster.Caching.Duration GetExpireAfterRead(TKey key, Entry value, BitFaster.Caching.Duration current) => current;

        public BitFaster.Caching.Duration GetExpireAfterUpdate(TKey key, Entry value, BitFaster.Caching.Duration current) => GetExpireAfterCreate(key, value);
    }
}
