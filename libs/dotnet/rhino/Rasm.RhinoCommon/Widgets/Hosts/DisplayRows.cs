using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rhino.Runtime;
using Rasm.Skia.Editing;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DisplayRows {

    private readonly SortedDictionary<rhino_display_pool, Pool> _pools = [];
    private readonly List<Action> _clear = [];
    private readonly List<Error> _faults = [];
    private readonly OrderedDictionary<CommonObject, (nint Pointer, Option<uint> Crc, Option<RailShape> Rail)> _geometry = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<RailShape, uint> _rails = [];
    private readonly Pool<nint> _pointers = new(rhino_display_pool.geometries);

    internal DisplayRows() => _pools.Add(rhino_display_pool.geometries, _pointers);

    private ImmutableArray<Pool> Pools => field.IsDefault ? field = [.. _pools.Values] : field;

    internal Pool<T> Pool<T>(rhino_display_pool kind) where T : unmanaged {
        Pool<T> pool = new(kind);
        _pools.Add(kind, pool);
        return pool;
    }

    internal Dictionary<TKey, TValue> Cache<TKey, TValue>(IEqualityComparer<TKey>? comparer = null) where TKey : notnull {
        Dictionary<TKey, TValue> cache = [with(comparer)];
        _clear.Add(cache.Clear);
        return cache;
    }

    internal OrderedDictionary<TKey, TValue> Ordered<TKey, TValue>(IEqualityComparer<TKey>? comparer = null) where TKey : notnull {
        OrderedDictionary<TKey, TValue> cache = [with(comparer)];
        _clear.Add(cache.Clear);
        return cache;
    }

    internal Fin<Unit> Outcome => _faults.Count is 0 ? unit : Error.Many(toSeq(_faults));

    internal T Settled<T>(Fin<T> outcome) where T : struct => outcome.IfFail(error => Failing(error, default(T)));

    internal T Failing<T>(Error error, T fallback) {
        _faults.Add(error);
        return fallback;
    }

    internal static TValue Intern<TKey, TValue>(Dictionary<TKey, TValue> cache, TKey key, Func<TKey, TValue> create) where TKey : notnull where TValue : notnull
        => cache.TryGetValue(key, out TValue? held) ? held : cache[key] = create(key);

    internal static uint Index<TKey, TValue>(OrderedDictionary<TKey, TValue> cache, TKey key, Func<TKey, TValue> create) where TKey : notnull {
        int index = cache.IndexOf(key);
        _ = index >= 0 || cache.TryAdd(key, create(key));
        return (uint)(index >= 0 ? index : cache.Count - 1);
    }

    internal static rhino_range Indexed<T>(Option<T> held, Func<T, uint> first)
        => held.Map(value => new rhino_range { first = first(value), count = 1u }).IfNone(default(rhino_range));

    internal uint Geometry(GeometryBase geometry) => Geometry(geometry, None);

    internal uint Geometry(Rail rail) => Intern(_rails, rail.Shape, shape => {
        Curve curve = rail.Built();
        return Try.lift(() => Geometry(curve, Some(shape))).Run().MapFail(error => fun(curve.Dispose)().Return(error)).ThrowIfFail();
    });

    private uint Geometry(GeometryBase geometry, Option<RailShape> rail)
        => geometry.Disposed ? Failing(Fault.Of(RhinoReason.Missing, geometry.GetType()), 0u)
            : Index(_geometry, geometry, _ => (Interop.NativeGeometryConstPointer(geometry), geometry.DataCRC(0u) switch {
                var crc when crc is not 0u || geometry.DataCRC(1u) is not 1u => Some(crc),
                _ => None,
            }, rail));

    internal bool Shaped(DisplayRows other)
        => _geometry.Count == other._geometry.Count
        && Pools.Zip(other.Pools).All(static pair => pair.First.Kind is rhino_display_pool.values or rhino_display_pool.geometries || pair.First.Same(pair.Second))
        && _geometry.Zip(other._geometry).All(static pair => SameGeometry(pair.First, pair.Second));

    internal rhino_display_list Header(rhino_display_list header, Option<DisplayRows> prior) {
        _pointers.Rewritten([.. _geometry.Select((crossing, at) => prior.Exists(held => at < held._geometry.Count
            && SameGeometry(crossing, held._geometry.GetAt(at))) ? 0 : crossing.Value.Pointer)]);
        foreach (Pool pool in Pools) header.pools[(int)pool.Kind] = pool.Native;
        return header;
    }

    private static bool SameGeometry(KeyValuePair<CommonObject, (nint Pointer, Option<uint> Crc, Option<RailShape> Rail)> left,
        KeyValuePair<CommonObject, (nint Pointer, Option<uint> Crc, Option<RailShape> Rail)> right)
        => left.Value.Crc.IsSome && left.Value.Crc == right.Value.Crc
            && (ReferenceEquals(left.Key, right.Key) || (left.Value.Rail.IsSome && left.Value.Rail == right.Value.Rail));

    internal void Clear() {
        foreach (Pool pool in Pools) pool.Clear();
        foreach (Action clear in _clear) clear();
        foreach (uint rail in _rails.Values) _geometry.GetAt((int)rail).Key.Dispose();
        _rails.Clear();
        _geometry.Clear();
        _faults.Clear();
    }
}

internal sealed class DisplayIdentity {
    internal readonly record struct TargetKey(Key Key, Option<Guid> Viewport, Option<WidgetRole> Role, Option<double> Choice);
    internal readonly record struct Site(Option<Key> Occurrence, Option<Guid> Viewport) {
        internal static Site Of(WidgetPart part) => new(part.HoverInstance || part.Group.Bind(static group => group.HoverInstance), part.Viewport);

        internal static Option<T> Resolve<T>(IEnumerable<T> candidates, Site target, Site owner, Func<T, Site> site, Func<T, bool>? self = null) {
            Option<Key> local = target.Occurrence.Match(Some: key => owner.Occurrence.Map(key.Under), None: () => owner.Occurrence);
            Option<Guid> viewport = target.Viewport || owner.Viewport;
            return candidates.Select(row => (Row: row, At: site(row))).Where(row =>
                    (row.At.Viewport.IsNone || row.At.Viewport == viewport)
                    && (row.At.Occurrence == local || row.At.Occurrence == target.Occurrence))
                .GroupBy(row => (row.At.Occurrence == local, row.At.Viewport == viewport, self?.Invoke(row.Row) ?? false))
                .OrderByDescending(static group => group.Key).FirstOrDefault()?.Take(2).ToArray() is [var owned] ? Some(owned.Row) : None;
        }
    }

    private readonly OrderedDictionary<(Key Key, int Component), Unit> _components = [];
    private readonly OrderedDictionary<TargetKey, Unit> _parts = [];
    private readonly OrderedDictionary<(object Identity, int Ordinal), Unit> _apertures = [];

    internal ulong Component(Key key, int component) => DisplayRows.Index(_components, (key, component), static _ => unit) + 1ul;

    internal ulong Part(TargetKey target) => DisplayRows.Index(_parts, target, static _ => unit) + 1ul;

    internal ulong Aperture(object identity, int ordinal) => DisplayRows.Index(_apertures, (identity, ordinal), static _ => unit) + 1ul;

    internal static Option<TargetKey> Target(WidgetPart part)
        => part.StableTarget.Map(key => new TargetKey(key, part.Viewport, part.FocusKey.IsSome ? None : Some(part.Role),
            part.Input is PartInput.Choose choice ? Some(choice.Value) : None));

    internal static bool Same(WidgetPart first, WidgetPart second)
        => first.Input.GetType() == second.Input.GetType() && first.Keyed == second.Keyed
            && Target(first).Match(Some: target => Target(second) == Some(target), None: () => first.SharesTarget(second));
}

internal abstract class Pool(rhino_display_pool kind) {
    public rhino_display_pool Kind { get; } = kind;

    public abstract rhino_span Native { get; }

    public abstract void Clear();

    public abstract bool Same(Pool other);

    public static bool Equal<T>(in T left, in T right) where T : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in left)).SequenceEqual(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in right)));
}

internal sealed class Pool<T>(rhino_display_pool kind) : Pool(kind) where T : unmanaged {

    // --- [STORAGE]

    private T[] _rows = [];
    private int _count;

    public ReadOnlySpan<T> Rows => _rows.AsSpan(0, _count);

    public ReadOnlyMemory<T> Held => _rows.AsMemory(0, _count);

    public override unsafe rhino_span Native => new() { data = _count is 0 ? null : (void*)Marshal.UnsafeAddrOfPinnedArrayElement(_rows, 0), count = (nuint)_count };

    private Span<T> Free(int count) {
        _rows = checked(_count + count) <= _rows.Length ? _rows : Grown(_count + count);
        return _rows.AsSpan(_count, count);
    }

    private T[] Grown(int needed) {
        T[] grown = GC.AllocateUninitializedArray<T>((int)System.Numerics.BitOperations.RoundUpToPowerOf2((uint)needed), pinned: true);
        Rows.CopyTo(grown);
        return grown;
    }

    public override void Clear() => _count = 0;

    public override bool Same(Pool other) => other is Pool<T> held && MemoryMarshal.AsBytes(Rows).SequenceEqual(MemoryMarshal.AsBytes(held.Rows));

    // --- [ROWS]

    public uint Add(T row) {
        MemoryMarshal.GetReference(Free(1)) = row;
        return (uint)_count++;
    }

    public rhino_range Add(ReadOnlySpan<T> added) {
        added.CopyTo(Free(added.Length));
        _count += added.Length;
        return new() { first = (uint)(_count - added.Length), count = (uint)added.Length };
    }

    public rhino_range Rewritten(ReadOnlySpan<T> rows) {
        Clear();
        return Add(rows);
    }

    public rhino_range Add<TSource>(Seq<TSource> sources, Func<TSource, T> row) => Each(sources, source => Add(row(source)));

    public rhino_range Each<TSource>(Seq<TSource> sources, Action<TSource> add) {
        uint first = (uint)_count;
        sources.Iter(add);
        return new() { first = first, count = (uint)_count - first };
    }

    public (rhino_range Shown, rhino_range Alternate) AddAlternates((T Shown, T Alternate)[] rows) {
        rhino_range shown = Add(System.Array.ConvertAll(rows, static row => row.Shown));
        return (shown, System.Array.TrueForAll(rows, static row => Equal(in row.Shown, in row.Alternate))
            ? shown : Add(System.Array.ConvertAll(rows, static row => row.Alternate)));
    }
}

