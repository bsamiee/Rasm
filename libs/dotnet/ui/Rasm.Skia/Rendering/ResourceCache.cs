using System.Collections.Generic;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ResourceLease : IDisposable {
    private readonly Lock _gate = new();
    private Dictionary<object, IDisposable>? _held = [with(ReferenceEqualityComparer.Instance)];

    internal void Pin(IDisposable resource) => Pin(resource, resource);

    internal void Pin(IDisposable resource, object identity) {
        IDisposable? rejected;
        lock (_gate)
            rejected = _held switch {
                null => resource,
                var held when held.TryAdd(identity, resource) || ReferenceEquals(held[identity], resource) => null,
                _ => resource,
            };

        rejected?.Dispose();
    }

    public void Dispose() {
        Dictionary<object, IDisposable>? held;
        lock (_gate)
            (held, _held) = (_held, null);

        Optional(held).Iter(static resources => Disposables.DisposeAll(toSeq(resources.Values).Map<Action>(static resource => resource.Dispose)));
    }
}

internal sealed class DerivedCache<TOwner, TKey, TValue>(int capacity) where TOwner : class where TKey : notnull {
    private readonly ConditionalWeakTable<TOwner, FastConcurrentLru<TKey, TValue>> _held = [];
    private readonly ConditionalWeakTable<TOwner, FastConcurrentLru<TKey, TValue>>.CreateValueCallback _create = _ => new(capacity);

    internal TValue GetOrAdd(TOwner owner, TKey key, Func<TKey, TOwner, TValue> derive) => _held.GetValue(owner, _create).GetOrAdd(key, derive, owner);
}

internal interface ICacheSlot : IDisposable {
    public Seq<(long Touched, long Bytes, Func<bool> Evict)> Entries { get; }
}

public sealed record RenderCachePolicy {
    public static RenderCachePolicy Default { get; } = new();

    public int Capacity { get; init; } = 1024;
    public long ByteBudget { get; init; } = GC.GetGCMemoryInfo().TotalAvailableMemoryBytes / 64L;
    public NodaTime.Duration Idle { get; init; } = NodaTime.Duration.FromSeconds(30);
    public int SubtreeNodes { get; init; } = 8;
}

internal sealed class ResourcePool : IDisposable {
    private readonly CancellationTokenSource _shutdown = new();
    private long _bytes;
    private long _trimmed = long.MinValue;
    private long _frame = long.MinValue;

    internal ResourcePool(RenderCachePolicy policy) => (Policy, Stopping) = (policy, _shutdown.Token);

    private Seq<ICacheSlot> Slots { get; set; }
    internal RenderCachePolicy Policy { get; }
    internal CancellationToken Stopping { get; }
    internal long Frame => Volatile.Read(ref _frame);

    internal void Join(ICacheSlot slot) => Slots = Slots.Add(slot);

    internal void Charge(long bytes) => Interlocked.Add(ref _bytes, bytes);

    internal void Trim(NodaTime.Duration now) {
        long shown = Frame;
        Volatile.Write(ref _frame, long.Max(shown, long.CreateSaturating(now.ToInt128Nanoseconds() / NodaTime.NodaConstants.NanosecondsPerTick)));
        long excess = Volatile.Read(ref _bytes) - Policy.ByteBudget;
        Int128 idleTicks = Policy.Idle.ToInt128Nanoseconds() / NodaTime.NodaConstants.NanosecondsPerTick;
        if (excess <= 0L && (Int128)shown - _trimmed < idleTicks)
            return;

        _trimmed = shown;
        foreach ((long touched, long bytes, Func<bool> evict) in Slots.Bind(static slot => slot.Entries).OrderBy(static held => held.Touched)) {
            bool idle = (Int128)shown - touched >= idleTicks;
            if (!idle && (excess <= 0L || touched >= shown))
                break;

            if ((idle || bytes > 0L) && evict())
                excess -= bytes;
        }
    }

    public void Dispose() => Disposables.DisposeAll([_shutdown.Cancel, _shutdown.Dispose, .. Slots.Map<Action>(static slot => slot.Dispose)]);
}

internal sealed class ResourceCache<TKey, TValue> : ICacheSlot where TKey : notnull where TValue : notnull {
    private sealed class Entry(TValue value, long bytes, Action release) : IDisposable {
        internal TValue Value { get; } = value;
        internal long Bytes { get; } = bytes;
        internal long Touched { get => Volatile.Read(ref field); set => Volatile.Write(ref field, value); }

        public void Dispose() => release();
    }

    private readonly Action<TValue>? _release;
    private readonly ResourcePool? _pool;
    private readonly IScopedCache<TKey, Entry> _cache;
    private bool _disposed;

    internal ResourceCache(Action<TValue>? release = null, ResourcePool? pool = null) {
        (_release, _pool) = (release, pool);
        _cache = new ConcurrentLruBuilder<TKey, Entry>().WithCapacity((pool?.Policy ?? RenderCachePolicy.Default).Capacity).AsScopedCache().WithAtomicGetOrAdd().Build();
        pool?.Join(this);
    }

    public Seq<(long Touched, long Bytes, Func<bool> Evict)> Entries
        => toSeq(_cache).Choose(held => {
            using Lifetime<Entry>? lease = held.Value.TryCreateLifetime(out Lifetime<Entry>? live) ? live : null;
            return Optional(lease).Map(scope => {
                Entry entry = scope.Value;
                long touched = entry.Touched;
                return (Touched: touched, entry.Bytes, Evict: (Func<bool>)(() => entry.Touched == touched && _cache.TryRemove(held.Key)));
            });
        }).Strict();

    internal TValue GetOrAdd(ResourceLease resources, TKey key, Func<TValue> make) => Hold(resources, Acquire(key, _ => Counted(make())));

    internal Fin<TValue> GetOrAdd(ResourceLease resources, TKey key, Func<Fin<TValue>> make) => Try.lift(() => Hold(resources, Acquire(key, _ => make().Map(value => Counted(value))))).Run();

    internal Fin<TValue> GetOrAdd<TOwner>(ResourceLease resources, TKey key, Func<TKey, Fin<TOwner>> acquire, Func<TOwner, Fin<TValue>> make)
        where TOwner : IDisposable
        => Try.lift(() => Hold(resources, Acquire(key, lookup =>
            acquire(lookup).Bind(owner => Try.lift(() => make(owner)).Run().BiMap(
                Succ: value => Counted(value, owner),
                Fail: error => owner.Using(_ => error)))))).Run();

    internal Fin<TResult> Use<TResult>(TKey key, Func<Fin<TValue>> make, Func<TValue, TResult> project)
        => Try.lift(() => Acquire(key, _ => make().Map(value => Counted(value)))).Run().Map(lease => lease.Using(held => project(held.Value.Value)));

    private Entry Counted(TValue value, IDisposable? owner = null) {
        long bytes = _pool is null ? 0L : Bytes(value);
        _pool?.Charge(bytes);
        return new(value, bytes, () => {
            try {
                _release?.Invoke(value);
            } finally {
                _pool?.Charge(-bytes);
                owner?.Dispose();
            }
        });
    }

    private static long Bytes(TValue value) {
        return value switch {
            SKImage image => Pixels(image),
            SKPicture picture => picture.ApproximateBytesUsed,
            Decoded decoded => decoded.ApproximateBytes,
            Option<SKImage> image => image.Map(Pixels).IfNone(0L),
            Option<SKPicture> picture => picture.Map(static held => held.ApproximateBytesUsed).IfNone(0),
            Option<Paint.Image> image => image.Map(static held => Pixels(held.Source)).IfNone(0L),
            _ => 0L,
        };

        static long Pixels(SKImage image) => image.Info.BytesSize64 * (image.IsTextureBacked ? 4L : 3L) / 3L;
    }

    private Lifetime<Entry> Acquire(TKey key, Func<TKey, Fin<Entry>> make) {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed), this);
        try {
            Lifetime<Entry> lease = _cache.ScopedGetOrAdd(key, lookup => {
                ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed), this);
                return new Scoped<Entry>(make(lookup).IfFail(static error => throw error.ToException()));
            });
            if (_pool is not null)
                lease.Value.Touched = _pool.Frame;
            return lease;
        } finally {
            if (Volatile.Read(ref _disposed))
                _cache.TryRemove(key);
        }
    }

    private static TValue Hold(ResourceLease resources, Lifetime<Entry> lease) {
        Entry entry = lease.Value;
        resources.Pin(lease, entry);
        return entry.Value;
    }

    public void Dispose() {
        if (!Interlocked.Exchange(ref _disposed, value: true))
            _cache.Clear();
    }
}
