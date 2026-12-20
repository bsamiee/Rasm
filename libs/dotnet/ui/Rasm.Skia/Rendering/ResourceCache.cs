using BitFaster.Caching;
using BitFaster.Caching.Lru;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

internal sealed class ResourceCache<TKey, TValue> : IDisposable where TKey : notnull where TValue : notnull {
    private readonly Action<TValue>? _release;
    private readonly Func<TValue, long>? _weight;
    private readonly long _maxBytes;
    private readonly IScopedCache<TKey, Entry> _cache;
    private long _totalBytes;

    internal ResourceCache(Action<TValue>? release = null, int capacity = 512, long maxBytes = 0L, long maxIdleMs = 10_000L, Func<TValue, long>? weight = null) {
        (_release, _maxBytes) = (release, maxBytes);
        _weight = maxBytes > 0L ? weight ?? Bytes : null;
        _cache = new ConcurrentLruBuilder<TKey, Entry>()
            .WithCapacity(capacity)
            .WithExpireAfterAccess(TimeSpan.FromMilliseconds(maxIdleMs))
            .AsScopedCache()
            .WithAtomicGetOrAdd()
            .Build();
    }

    private static long Bytes(TValue value) => value switch {
        SKImage image => image.Info.BytesSize64,
        SKPicture picture => picture.ApproximateBytesUsed,
        Decoded decoded => decoded.ApproximateBytes,
        _ => 0L,
    };

    internal bool Contains(TKey key) {
        bool found = _cache.ScopedTryGet(key, out Lifetime<Entry>? lease);
        using (lease) return found;
    }

    internal TValue GetOrAdd(ResourceLease resources, TKey key, Func<TValue> make)
        => Hold(resources, Acquire(key, make));

    internal Fin<TValue> GetOrAdd(ResourceLease resources, TKey key, Func<Fin<TValue>> make)
        => Try.lift(() => Hold(resources, Acquire(key, () => make().ThrowIfFail()))).Run();

    internal Fin<TResult> Use<TResult>(TKey key, Func<Fin<TValue>> make, Func<TValue, TResult> project)
        => Try.lift(() => Acquire(key, () => make().ThrowIfFail())).Run().Map(lease => lease.Using(held => project(held.Value.Value)));

    internal Fin<TValue> GetOrAdd<TOwner>(ResourceLease resources, TKey key, Func<TKey, Fin<TOwner>> acquire, Func<TOwner, Fin<TValue>> make)
        where TOwner : IDisposable
        => Try.lift(() => Hold(resources, _cache.ScopedGetOrAdd(key, lookup => new Scoped<Entry>(
            acquire(lookup).Bind(owner => Try.lift(() => make(owner)).Run().BiMap(
                Succ: value => Counted(value, owner),
                Fail: error => owner.Using(_ => error))).ThrowIfFail())))).Run();

    internal void Store(TKey key, TValue value) {
        bool inserted = false;
        using Lifetime<Entry> lease = Acquire(key, () => {
            inserted = true;
            return value;
        });
        if (!inserted)
            _release?.Invoke(value);
    }

    private Entry Counted(TValue value, IDisposable? owner = null) {
        long bytes = _weight?.Invoke(value) ?? 0L;
        if (bytes > 0L)
            Interlocked.Add(ref _totalBytes, bytes);
        return new(value, () => {
            try {
                _release?.Invoke(value);
            } finally {
                if (bytes > 0L)
                    Interlocked.Add(ref _totalBytes, -bytes);
                owner?.Dispose();
            }
        });
    }

    private Lifetime<Entry> Acquire(TKey key, Func<TValue> make)
        => _cache.ScopedGetOrAdd(key, _ => new Scoped<Entry>(Counted(make())));

    private static TValue Hold(ResourceLease resources, Lifetime<Entry> lease) {
        Entry entry = lease.Value;
        resources.Pin(lease, entry);
        return entry.Value;
    }

    internal void Trim() {
        long live = Volatile.Read(ref _totalBytes);
        if (live > _maxBytes && _cache.Policy.Eviction is { HasValue: true, Value: { } eviction })
            eviction.Trim((int)Math.Ceiling(_cache.Count * (1d - (double)_maxBytes / live)));
    }

    public void Dispose() => _cache.Clear();

    private sealed class Entry(TValue value, Action release) : IDisposable {
        internal TValue Value { get; } = value;

        public void Dispose() => release();
    }
}
