using System.Collections.Concurrent;
using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Data;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MemoryInterpreter(IO<Instant> now, Option<NodaTime.Duration> defaultExpiry, FavorWarmPartition fallback, Map<string, FavorWarmPartition> capacities)
    : StoreInterpreter(now) {
    private static readonly TimeSpan s_horizonSpan = ComputeHorizonSpan();
    private static readonly NodaTime.Duration s_horizonDuration = NodaTime.Duration.FromTimeSpan(s_horizonSpan);
    private static readonly BitFaster.Caching.Duration s_horizon = BitFaster.Caching.Duration.FromTimeSpan(s_horizonSpan);

    private readonly Lock _regionGate = new();
    private HashMap<string, Region> _regions;
    private bool _closed;

    protected internal override StoreCapabilities Capabilities => StoreCapabilities.Cache | StoreCapabilities.LocalCache;

    public override ValueTask DisposeAsync() {
        Seq<Region> remaining;
        lock (_regionGate) {
            _closed = true;
            remaining = toSeq(_regions.Values);
            _regions = default;
        }

        remaining.Iter(static region => region.Dispose());
        return base.DisposeAsync();
    }

    protected internal override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TKey, TValue>(string region, TKey key, bool allowStale)
        => IO.lift(() => FindRegion(region))
            .Bind(found => found.Match<IO<CacheLookup<TValue>>>(
                Some: held => held is Region<TKey, TValue> typed
                    ? typed.Lookup(key, Now)
                    : IO.fail<CacheLookup<TValue>>(Fault.Of(DataReason.Invalid, (Region: region, Key: typeof(TKey), Value: typeof(TValue)))),
                None: static () => IO.pure<CacheLookup<TValue>>(new CacheLookup<TValue>.Miss())))
            .Map(IO.pure);

    protected internal override Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TValue>(string region, string key, StoreCodec<TValue> codec, bool allowStale)
        => LookupCache<string, TValue>(region, key, allowStale);

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy)
        => SupportedPolicy(region, policy)
            .Map(_ => ResolvedRegion<TKey, TValue>(region)
                .Bind(typed => typed.GetOrAdd(key, factory, Now, policy, defaultExpiry))
                .Map(IO.pure));

    protected internal override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => GetOrAdd(region, key, factory, policy);

    protected internal override Fin<IO<IO<Unit>>> SetCache<TKey, TValue>(string region, TKey key, TValue value, Option<CacheEntryPolicy> policy)
        => SupportedPolicy(region, policy)
            .Map(_ => ResolvedRegion<TKey, TValue>(region)
                .Bind(typed => typed.Set(key, value, Now, policy, defaultExpiry))
                .Map(IO.pure));

    protected internal override Fin<IO<IO<Unit>>> SetCache<TValue>(string region, string key, TValue value, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => SetCache(region, key, value, policy);

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Evict(region, key);

    protected internal override Fin<IO<IO<Unit>>> Evict<TKey>(string region, TKey key) => RemoveCache(region, key, CacheRemoval.Evict);

    protected internal override Fin<IO<IO<Unit>>> RemoveCacheKey(string region, string key, CacheRemoval mode) => RemoveCache(region, key, mode);

    protected internal override Fin<IO<IO<Unit>>> RemoveCache<TKey>(string region, TKey key, CacheRemoval mode)
        => mode switch {
            CacheRemoval.Expire => Fault.Of(DataReason.Unsupported, (Engine: typeof(MemoryInterpreter), Region: region, Mode: mode)),
            CacheRemoval.Evict => Changed(region, (held, _) => held.Remove(key, cancelRunning: false)),
            CacheRemoval.Remove => Changed(region, (held, _) => held.Remove(key, cancelRunning: true)),
        };

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Changed(region, (held, _) => held.EvictTags([tag]));

    protected internal override Fin<IO<IO<Unit>>> EvictTags(string region, Seq<string> tags)
        => tags.IsEmpty ? IO.pure(IO.pure(unit)) : Changed(region, (held, _) => held.EvictTags(tags));

    protected internal override Fin<IO<IO<Unit>>> Retain<TKey>(string region, Func<TKey, bool> keep) => Changed(region, (held, at) => held.Retain(keep, at));

    private static Fin<Unit> SupportedPolicy(string region, Option<CacheEntryPolicy> policy)
        => Fault.Unless(
            policy.ForAll(static held => held is {
                FailSafeMax.IsNone: true,
                FailSafeThrottle.IsNone: true,
                SoftTimeout.IsNone: true,
                HardTimeout.IsNone: true,
                Jitter.IsNone: true,
                EagerRefresh.IsNone: true,
                Size.IsNone: true,
            }),
            DataReason.Unsupported,
            (Engine: typeof(MemoryInterpreter), Region: region, Policy: policy));

    private IO<Region<TKey, TValue>> ResolvedRegion<TKey, TValue>(string region) where TKey : notnull
        => IO.lift(() => {
            lock (_regionGate) {
                ObjectDisposedException.ThrowIf(_closed, this);
                return _regions.Find(region).IfNone(() => {
                    Region created = new Region<TKey, TValue>(region, capacities.Find(region).IfNone(fallback));
                    _regions = _regions.Add(region, created);
                    return created;
                });
            }
        })
            .Bind(held => held is Region<TKey, TValue> typed
                ? IO.pure(typed)
                : IO.fail<Region<TKey, TValue>>(Fault.Of(DataReason.Invalid, (Region: region, Key: typeof(TKey), Value: typeof(TValue)))));

    private Fin<IO<IO<Unit>>> Changed(string region, Func<Region, Instant, Fin<Unit>> change)
        => Now.Bind(at => IO.lift(() => FindRegion(region).Map(held => change(held, at)).IfNone(unit))).Map(IO.pure);

    private Option<Region> FindRegion(string region) {
        lock (_regionGate) {
            ObjectDisposedException.ThrowIf(_closed, this);
            return _regions.Find(region);
        }
    }

    private static TimeSpan ComputeHorizonSpan() {
        BitFaster.Caching.Duration zero = BitFaster.Caching.Duration.FromMilliseconds(0);
        BitFaster.Caching.Duration epoch = BitFaster.Caching.Duration.SinceEpoch();
        TimeSpan span = TimeSpan.FromTicks(OperatingSystem.IsMacOS() ? 92_233_720_368_547_760L / 4L : TimeSpan.MaxValue.Ticks / 4L);
        while (span > TimeSpan.FromDays(1)) {
            BitFaster.Caching.Duration candidate = BitFaster.Caching.Duration.FromTimeSpan(span);
            if (candidate > zero && epoch + candidate > epoch)
                return span;
            span = TimeSpan.FromTicks(span.Ticks / 2L);
        }

        return span;
    }

    private static BitFaster.Caching.Duration ToBitFaster(NodaTime.Duration span)
        => span >= s_horizonDuration ? s_horizon : BitFaster.Caching.Duration.FromTimeSpan(span.ToTimeSpan());

    private abstract class Region : IDisposable {
        internal abstract Fin<Unit> Remove<TKey>(TKey key, bool cancelRunning);

        internal abstract Fin<Unit> Retain<TKey>(Func<TKey, bool> keep, Instant at);

        internal abstract Fin<Unit> EvictTags(Seq<string> tags);

        public abstract void Dispose();
    }

    private sealed class Region<TKey, TValue> : Region where TKey : notnull {
        private readonly string _name;
        private readonly ICache<TKey, Entry> _entries;
        private readonly Lock _indexGate = new();
        private readonly Dictionary<string, Dictionary<TKey, Entry>> _tagMembers = [with(StringComparer.Ordinal)];
        private readonly ConcurrentDictionary<string, long> _tagEpochs = new(StringComparer.Ordinal);
        private long _nextId;
        private long _generation;
        private bool _closed;

        internal Region(string name, ICapacityPartition capacity) {
            _name = name;
            _entries = new ConcurrentLruBuilder<TKey, Entry>()
                .WithCapacity(capacity)
                .WithExpireAfter(new EntryExpiry())
                .WithMetrics()
                .Build();
            if (_entries.Events.Value is { } events) {
                events.ItemRemoved += OnItemRemoved;
                events.ItemUpdated += OnItemUpdated;
            }
        }

        public override void Dispose() {
            Seq<Entry> remaining;
            lock (_indexGate) {
                Volatile.Write(ref _closed, true);
                if (_entries.Events.Value is { } events) {
                    events.ItemRemoved -= OnItemRemoved;
                    events.ItemUpdated -= OnItemUpdated;
                }

                remaining = toSeq(_entries).Map(static pair => pair.Value).Strict();
                _tagMembers.Clear();
            }

            _entries.Clear();
            remaining.Iter(static entry => entry.Invalidate(cancelRunning: true));
        }

        internal IO<CacheLookup<TValue>> Lookup(TKey key, IO<Instant> now)
            => now.Map(at => {
                ObjectDisposedException.ThrowIf(Volatile.Read(ref _closed), this);
                if (!_entries.TryGet(key, out Entry? current))
                    return new CacheLookup<TValue>.Miss();
                if (current.IsStale(at, _tagEpochs)) {
                    EvictExact(key, current, cancelRunning: false);
                    return new CacheLookup<TValue>.Miss();
                }

                return current.Stored.Match<CacheLookup<TValue>>(
                    Some: static held => new CacheLookup<TValue>.Fresh(held.Value),
                    None: static () => new CacheLookup<TValue>.Miss());
            });

        internal IO<Unit> Set(TKey key, TValue value, IO<Instant> now, Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry)
            => now.Map(at => {
                Option<NodaTime.Duration> lifetime = policy.Bind(static stated => stated.Expiry) || defaultExpiry;
                ImmutableArray<string> tags = NormalizedTags(policy);
                lock (_indexGate) {
                    ObjectDisposedException.ThrowIf(_closed, this);
                    long generation = Interlocked.Increment(ref _generation);
                    Entry entry = new(Interlocked.Increment(ref _nextId), generation, lifetime, tags, Some((value, at)));
                    _entries.AddOrUpdate(key, entry);
                    RegisterTagsLocked(key, entry);
                }

                return unit;
            });

        internal IO<TValue> GetOrAdd(TKey key, Func<IO<TValue>> factory, IO<Instant> now, Option<CacheEntryPolicy> policy, Option<NodaTime.Duration> defaultExpiry)
            => IO.liftVAsync(async env => {
                Instant at = await now.RunAsync(env).ConfigureAwait(false);
                while (true) {
                    env.Token.ThrowIfCancellationRequested();
                    ObjectDisposedException.ThrowIf(Volatile.Read(ref _closed), this);
                    if (_entries.TryGet(key, out Entry? current)) {
                        if (current.IsStale(at, _tagEpochs)) {
                            EvictExact(key, current, cancelRunning: false);
                            continue;
                        }

                        if (current.Stored.Match<Outcome>(Some: static held => new Outcome.Value(held.Value), None: static () => new Outcome.Retry())
                            is Outcome.Value { Held: var cached })
                            return cached;

                        if (await AwaitExistingAsync(key, current, factory, now, env).ConfigureAwait(false) is Outcome.Value { Held: var awaited })
                            return awaited;

                        EvictExact(key, current, cancelRunning: false);
                        continue;
                    }

                    Option<NodaTime.Duration> lifetime = policy.Bind(static stated => stated.Expiry) || defaultExpiry;
                    long generation = Volatile.Read(ref _generation);
                    Entry candidate = new(Interlocked.Increment(ref _nextId), generation, lifetime, NormalizedTags(policy), None);
                    Entry winner = _entries.GetOrAdd(key, static (_, pending) => pending, candidate);
                    if (!ReferenceEquals(winner, candidate)) {
                        candidate.Invalidate(cancelRunning: true);
                        continue;
                    }

                    bool registered;
                    lock (_indexGate) {
                        registered = !_closed && !candidate.IsInvalidated && !candidate.IsTagInvalidated(_tagEpochs);
                        if (registered)
                            RegisterTagsLocked(key, candidate);
                    }

                    if (!registered) {
                        EvictExact(key, candidate, cancelRunning: true);
                        continue;
                    }

                    if (await AwaitExistingAsync(key, candidate, factory, now, env).ConfigureAwait(false) is Outcome.Value { Held: var computed })
                        return computed;

                    EvictExact(key, candidate, cancelRunning: false);
                }
            });

        internal override Fin<Unit> Remove<TOther>(TOther key, bool cancelRunning) {
            if (key is not TKey held)
                return Fault.Of(DataReason.Invalid, (Region: _name, Key: typeof(TOther), Held: typeof(TKey)));
            Entry? removed;
            lock (_indexGate) {
                _ = Interlocked.Increment(ref _generation);
                if (!_entries.TryRemove(held, out removed))
                    return unit;
                UnregisterTagsLocked(held, removed);
            }

            removed.Invalidate(cancelRunning);
            return unit;
        }

        internal override Fin<Unit> Retain<TOther>(Func<TOther, bool> keep, Instant at) {
            if (keep is not Func<TKey, bool> typed)
                return Fault.Of(DataReason.Invalid, (Region: _name, Key: typeof(TOther), Held: typeof(TKey)));
            Seq<KeyValuePair<TKey, Entry>> victims = toSeq(_entries)
                .Filter(entry => entry.Value.IsStale(at, _tagEpochs) || !typed(entry.Key))
                .Strict();
            victims.Iter(pair => EvictExact(pair.Key, pair.Value, cancelRunning: false));
            return unit;
        }

        internal override Fin<Unit> EvictTags(Seq<string> tags) {
            List<(TKey Key, Entry Entry)> victims = [];
            lock (_indexGate) {
                long invalidation = Interlocked.Increment(ref _generation);
                foreach (string tag in tags) {
                    _tagEpochs[tag] = invalidation;
                    if (_tagMembers.Remove(tag, out Dictionary<TKey, Entry>? members)) {
                        foreach (KeyValuePair<TKey, Entry> member in members)
                            victims.Add((member.Key, member.Value));
                    }
                }
            }

            foreach ((TKey key, Entry entry) in victims) {
                entry.Invalidate(cancelRunning: false);
                _ = _entries.TryRemove(KeyValuePair.Create(key, entry));
                UnregisterTags(key, entry);
            }

            return unit;
        }

        private async ValueTask<Outcome> AwaitExistingAsync(TKey key, Entry entry, Func<IO<TValue>> factory, IO<Instant> now, EnvIO env) {
            return entry.Join() switch {
                JoinOutcome.Immediate { Held: var immediate } => new Outcome.Value(immediate),
                JoinOutcome.Retry => new Outcome.Retry(),
                JoinOutcome.Starter { Sink: var sink, FillToken: var fillToken } => await StartFillAsync(fillToken, sink).ConfigureAwait(false),
                JoinOutcome.Follower { Task: var running } => await WaitJoinedAsync(running).ConfigureAwait(false),
            };

            ValueTask<Outcome> StartFillAsync(CancellationToken fillToken, TaskCompletionSource<(TValue Value, Instant StoredAt)> sink) {
                _ = RunFillAsync(fillToken, sink);
                return WaitJoinedAsync(sink.Task);
            }

            async ValueTask<Outcome> WaitJoinedAsync(Task<(TValue Value, Instant StoredAt)> running) {
                try {
                    (TValue value, _) = await running.WaitAsync(env.Token).ConfigureAwait(false);
                    return new Outcome.Value(value);
                } finally {
                    if (entry.Leave())
                        EvictExact(key, entry, cancelRunning: false);
                }
            }

            async Task RunFillAsync(CancellationToken fillToken, TaskCompletionSource<(TValue Value, Instant StoredAt)> sink) {
                Fin<(TValue Value, Instant StoredAt)> result;
                try {
                    result = await IO.liftVAsync(async () => {
                        using EnvIO scope = EnvIO.New(token: fillToken, syncContext: env.SyncContext);
                        TValue value = await IO.lift(factory).Flatten().RunAsync(scope).ConfigureAwait(false);
                        Instant storedAt = await now.RunAsync(scope).ConfigureAwait(false);
                        fillToken.ThrowIfCancellationRequested();
                        bool keep;
                        lock (_indexGate) {
                            keep = !_closed && !entry.IsInvalidated && !entry.IsTagInvalidated(_tagEpochs);
                            if (keep)
                                entry.Complete(value, storedAt);
                            else {
                                entry.Invalidate(cancelRunning: false);
                                UnregisterTagsLocked(key, entry);
                            }
                        }

                        _ = keep ? _entries.TryGet(key, out _) : _entries.TryRemove(KeyValuePair.Create(key, entry));
                        return (Value: value, StoredAt: storedAt);
                    }).Try().runFin.As().RunAsync(CancellationToken.None).ConfigureAwait(false);
                } finally {
                    entry.ReleaseFill();
                }

                _ = result.Match(
                    Succ: sink.TrySetResult,
                    Fail: error => {
                        EvictExact(key, entry, cancelRunning: false);
                        return fillToken.IsCancellationRequested && DataReason.IsCancelled(error)
                            ? sink.TrySetCanceled(fillToken)
                            : sink.TrySetException(error.ToException());
                    });
            }
        }

        private void EvictExact(TKey key, Entry entry, bool cancelRunning) {
            entry.Invalidate(cancelRunning);
            _ = _entries.TryRemove(KeyValuePair.Create(key, entry));
            UnregisterTags(key, entry);
        }

        private void OnItemRemoved(object? sender, ItemRemovedEventArgs<TKey, Entry> args) {
            if (args.Value is not { } entry)
                return;
            UnregisterTags(args.Key, entry);
            entry.Invalidate(cancelRunning: false);
        }

        private void OnItemUpdated(object? sender, ItemUpdatedEventArgs<TKey, Entry> args) {
            if (args.OldValue is not { } oldEntry || oldEntry.Id == args.NewValue?.Id)
                return;
            UnregisterTags(args.Key, oldEntry);
            oldEntry.Invalidate(cancelRunning: false);
        }

        private void RegisterTagsLocked(TKey key, Entry entry) {
            foreach (string tag in entry.Tags) {
                if (!_tagMembers.TryGetValue(tag, out Dictionary<TKey, Entry>? members)) {
                    members = [];
                    _tagMembers[tag] = members;
                }

                members[key] = entry;
            }
        }

        private void UnregisterTags(TKey key, Entry entry) {
            if (entry.Tags.IsEmpty)
                return;
            lock (_indexGate)
                UnregisterTagsLocked(key, entry);
        }

        private void UnregisterTagsLocked(TKey key, Entry entry) {
            foreach (string tag in entry.Tags) {
                if (_tagMembers.TryGetValue(tag, out Dictionary<TKey, Entry>? members)
                    && members.TryGetValue(key, out Entry? current)
                    && current.Id == entry.Id) {
                    _ = members.Remove(key);
                    if (members.Count is 0)
                        _ = _tagMembers.Remove(tag);
                }
            }
        }

        private static ImmutableArray<string> NormalizedTags(Option<CacheEntryPolicy> policy)
            => policy.Match<ImmutableArray<string>>(
                Some: static stated => stated.Tags.IsEmpty ? [] : [.. stated.Tags.Distinct(StringComparer.Ordinal)],
                None: static () => []);

        private closed record Outcome {
            internal sealed record Value(TValue Held) : Outcome;

            internal sealed record Retry : Outcome;
        }

        private closed record JoinOutcome {
            internal sealed record Immediate(TValue Held) : JoinOutcome;

            internal sealed record Starter(TaskCompletionSource<(TValue Value, Instant StoredAt)> Sink, CancellationToken FillToken) : JoinOutcome;

            internal sealed record Follower(Task<(TValue Value, Instant StoredAt)> Task) : JoinOutcome;

            internal sealed record Retry : JoinOutcome;
        }

        private sealed class EntryExpiry : IExpiryCalculator<TKey, Entry> {
            public BitFaster.Caching.Duration GetExpireAfterCreate(TKey key, Entry value) => value.WallRemaining() ?? s_horizon;

            public BitFaster.Caching.Duration GetExpireAfterRead(TKey key, Entry value, BitFaster.Caching.Duration current) => value.WallRemaining() ?? s_horizon;

            public BitFaster.Caching.Duration GetExpireAfterUpdate(TKey key, Entry value, BitFaster.Caching.Duration current) => value.WallRemaining() ?? s_horizon;
        }

        private sealed record WallDeadline(BitFaster.Caching.Duration ExpiresAt);

        private sealed class Entry {
            private readonly Lock _gate = new();
            private readonly Option<NodaTime.Duration> _lifetime;
            private readonly long _startGeneration;
            private CancellationTokenSource? _cts;
            private TaskCompletionSource<(TValue Value, Instant StoredAt)>? _pending;
            private Option<(TValue Value, Instant StoredAt)> _stored;
            private WallDeadline? _wallDeadline;
            private int _waiters;
            private int _canceling;
            private bool _invalidated;
            private bool _finished;

            internal Entry(long id, long startGeneration, Option<NodaTime.Duration> lifetime, ImmutableArray<string> tags, Option<(TValue Value, Instant StoredAt)> stored) {
                Id = id;
                _startGeneration = startGeneration;
                _lifetime = lifetime;
                Tags = tags;
                _stored = stored;
                _finished = stored.IsSome;
                _cts = stored.IsSome ? null : new CancellationTokenSource();
                _wallDeadline = stored.IsSome
                    ? lifetime.Map(static span => new WallDeadline(BitFaster.Caching.Duration.SinceEpoch() + ToBitFaster(span))).ValueUnsafe()
                    : null;
            }

            internal long Id { get; }

            internal ImmutableArray<string> Tags { get; }

            internal bool IsInvalidated => Volatile.Read(ref _invalidated);

            internal Option<(TValue Value, Instant StoredAt)> Stored {
                get {
                    lock (_gate)
                        return _stored;
                }
            }

            internal bool IsStale(Instant at, ConcurrentDictionary<string, long> tagEpochs)
                => IsInvalidated || _lifetime.Exists(span => Stored.Exists(held => at - held.StoredAt >= span)) || IsTagInvalidated(tagEpochs);

            internal bool IsTagInvalidated(ConcurrentDictionary<string, long> tagEpochs) {
                if (Tags.IsEmpty)
                    return false;
                foreach (string tag in Tags) {
                    if (tagEpochs.TryGetValue(tag, out long invalidatedAt) && invalidatedAt > _startGeneration)
                        return true;
                }

                return false;
            }

            internal BitFaster.Caching.Duration? WallRemaining() {
                if (Volatile.Read(ref _wallDeadline) is not { } deadline)
                    return null;
                BitFaster.Caching.Duration now = BitFaster.Caching.Duration.SinceEpoch();
                return deadline.ExpiresAt > now ? deadline.ExpiresAt - now : BitFaster.Caching.Duration.FromMilliseconds(0);
            }

            internal void Complete(TValue value, Instant storedAt) {
                WallDeadline? deadline = _lifetime
                    .Map(static span => new WallDeadline(BitFaster.Caching.Duration.SinceEpoch() + ToBitFaster(span)))
                    .ValueUnsafe();
                lock (_gate)
                    _stored = Some((value, storedAt));
                Volatile.Write(ref _wallDeadline, deadline);
            }

            internal JoinOutcome Join() {
                lock (_gate) {
                    if (_invalidated)
                        return new JoinOutcome.Retry();
                    if (_stored.IsSome)
                        return _stored.Match<JoinOutcome>(
                            Some: static held => new JoinOutcome.Immediate(held.Value),
                            None: static () => new JoinOutcome.Retry());
                    if (_cts is null)
                        return new JoinOutcome.Retry();
                    _waiters++;
                    if (_pending is null) {
                        _pending = new TaskCompletionSource<(TValue Value, Instant StoredAt)>(TaskCreationOptions.RunContinuationsAsynchronously);
                        return new JoinOutcome.Starter(_pending, _cts.Token);
                    }

                    return new JoinOutcome.Follower(_pending.Task);
                }
            }

            internal bool Leave() {
                CancellationTokenSource? toCancel = null;
                bool orphaned = false;
                lock (_gate) {
                    if (_waiters > 0)
                        _waiters--;
                    if (_waiters is 0 && !_finished) {
                        Volatile.Write(ref _invalidated, value: true);
                        if (_cts is not null) {
                            _canceling++;
                            toCancel = _cts;
                        }

                        orphaned = true;
                    }
                }

                CancelAndRelease(toCancel);
                return orphaned;
            }

            internal void Invalidate(bool cancelRunning) {
                CancellationTokenSource? toCancel = null;
                CancellationTokenSource? toDispose = null;
                lock (_gate) {
                    Volatile.Write(ref _invalidated, value: true);
                    if (_pending is null && _cts is not null) {
                        _finished = true;
                        if (_canceling is 0) {
                            toDispose = _cts;
                            _cts = null;
                        }
                    } else if (cancelRunning && !_finished && _cts is not null) {
                        _canceling++;
                        toCancel = _cts;
                    }
                }

                CancelAndRelease(toCancel);
                toDispose?.Dispose();
            }

            internal void ReleaseFill() {
                CancellationTokenSource? toDispose = null;
                lock (_gate) {
                    _finished = true;
                    if (_canceling is 0) {
                        toDispose = _cts;
                        _cts = null;
                    }
                }

                toDispose?.Dispose();
            }

            private void CancelAndRelease(CancellationTokenSource? target) {
                if (target is null)
                    return;
                try {
                    target.Cancel();
                } finally {
                    CancellationTokenSource? toDispose = null;
                    lock (_gate) {
                        _canceling--;
                        if (_finished && _canceling is 0) {
                            toDispose = _cts;
                            _cts = null;
                        }
                    }

                    toDispose?.Dispose();
                }
            }
        }
    }
}
