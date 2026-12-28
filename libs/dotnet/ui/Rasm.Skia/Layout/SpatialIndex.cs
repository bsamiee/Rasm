using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Figures;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct SpatialEntry<T>(SKRect Bounds, T Item, int Order) where T : notnull;

public sealed class SpatialIndex<T> where T : notnull {
    private sealed class EnvelopeDistance : IItemDistance<Envelope, (Envelope Bounds, SpatialEntry<T> Entry)> {
        public double Distance(IBoundable<Envelope, (Envelope Bounds, SpatialEntry<T> Entry)> item1, IBoundable<Envelope, (Envelope Bounds, SpatialEntry<T> Entry)> item2)
            => item1.Bounds.Distance(item2.Bounds);
    }

    private static readonly EnvelopeDistance s_distance = new();

    private readonly ImmutableArray<(Envelope Bounds, SpatialEntry<T> Entry)> _entries;
    private readonly Option<STRtree<(Envelope Bounds, SpatialEntry<T> Entry)>> _tree;

    internal SpatialIndex(Seq<(SKRect Bounds, T Item)> items) {
        _entries = [.. items.Map(static (item, order) => new SpatialEntry<T>(item.Bounds, item.Item, order))
            .Filter(static entry => SpatialIndex.Finite(entry.Bounds))
            .Map(static entry => (EnvelopeOf(entry.Bounds), entry with { Bounds = entry.Bounds.Standardized }))];
        _tree = _entries.Length <= SpatialIndex.TreeThreshold ? None : Some(Build(_entries));
    }

    public int Count => _entries.Length;

    public Seq<T> Query(SKPoint point) => QueryEntries(point).Map(static entry => entry.Item);

    public Seq<T> Query(SKRect region) => QueryEntries(region).Map(static entry => entry.Item);

    public Seq<SpatialEntry<T>> QueryEntries(SKPoint point)
        => Figure.Placeable(point) ? QueryEntries(new Envelope(point.X, point.X, point.Y, point.Y)) : [];

    public Seq<SpatialEntry<T>> QueryEntries(SKRect region) => SpatialIndex.Finite(region) ? QueryEntries(EnvelopeOf(region)) : [];

    private Seq<SpatialEntry<T>> QueryEntries(Envelope region)
        => _tree.Match(
            Some: tree => toSeq(tree.Query(region).Select(static item => item.Entry).OrderBy(static entry => entry.Order)).Strict(),
            None: () => toSeq(from item in _entries where item.Bounds.Intersects(region) select item.Entry));

    public bool Overlaps(SKRect region) {
        SKRect box = region.Standardized;
        return box is { Width: > 0f, Height: > 0f } && SpatialIndex.Finite(box)
            && _tree.Match(Some: tree => tree.Query(EnvelopeOf(box)).Any(Intersects), None: () => _entries.Any(Intersects));

        bool Intersects((Envelope Bounds, SpatialEntry<T> Entry) item)
            => item.Entry.Bounds is { Width: > 0f, Height: > 0f } bounds && bounds.IntersectsWith(box);
    }

    public Option<T> Nearest(SKPoint point, float maxDistance = float.PositiveInfinity) {
        return Count > 0 && Figure.Placeable(point) && maxDistance >= 0f ? Search() : None;

        Option<T> Search() {
            Envelope probe = new(point.X, point.X, point.Y, point.Y);
            return _tree.Match(
                Some: tree => {
                    (Envelope bounds, _) = tree.NearestNeighbour(probe, item: default, s_distance);
                    double distance = bounds.Distance(probe);
                    return distance <= maxDistance
                        ? Some(tree.Query(new Envelope(
                                double.BitDecrement(point.X - distance), double.BitIncrement(point.X + distance),
                                double.BitDecrement(point.Y - distance), double.BitIncrement(point.Y + distance)))
                            .Where(item => item.Bounds.Distance(probe) == distance)
                            .MaxBy(static item => item.Entry.Order).Entry.Item)
                        : None;
                },
                None: () => Some(_entries.Select(entry => (entry.Entry, Distance: entry.Bounds.Distance(probe)))
                        .MinBy(static entry => (entry.Distance, -entry.Entry.Order)))
                    .Filter(entry => entry.Distance <= maxDistance).Map(static entry => entry.Entry.Item));
        }
    }

    private static STRtree<(Envelope Bounds, SpatialEntry<T> Entry)> Build(ImmutableArray<(Envelope Bounds, SpatialEntry<T> Entry)> entries) {
        STRtree<(Envelope Bounds, SpatialEntry<T> Entry)> tree = new();
        toSeq(entries).Iter(entry => tree.Insert(entry.Bounds, entry));
        tree.Build();
        return tree;
    }

    private static Envelope EnvelopeOf(SKRect rect) => new(rect.Left, rect.Right, rect.Top, rect.Bottom);
}

public readonly record struct KeyedEntry<T>(Key Key, T Item, int Order) where T : notnull;

public sealed class KeyedIndex<T> where T : notnull {
    private static class Cache<TOwner, TPolicy> where TOwner : class where TPolicy : notnull {
        internal static readonly ConditionalWeakTable<TOwner, FastConcurrentLru<TPolicy, KeyedIndex<T>>> s_indexes = [];
    }

    private readonly SpatialIndex<KeyedEntry<T>> _spatial;
    private readonly Seq<KeyedEntry<T>> _unbounded;
    private readonly FrozenDictionary<Key, Seq<int>> _orders;

    public Seq<KeyedEntry<T>> Entries { get; }

    public KeyedIndex(Seq<T> items, Func<T, Key> identity, Func<T, Option<SKRect>> bounds) {
        Seq<(KeyedEntry<T> Entry, Option<SKRect> Bounds)> built = items.Map((item, order) =>
            (new KeyedEntry<T>(identity(item), item, order), bounds(item).Filter(SpatialIndex.Finite))).Strict();
        Entries = built.Map(static held => held.Entry).Strict();
        _spatial = SpatialIndex.Of(built.Choose(static held => held.Bounds.Map(box => (box, held.Entry))));
        _unbounded = built.Filter(static held => held.Bounds.IsNone).Map(static held => held.Entry).Strict();
        _orders = Entries.GroupBy(static entry => entry.Key)
            .ToFrozenDictionary(static group => group.Key, static group => toSeq(group.Select(static entry => entry.Order)).Strict());
    }

    public static KeyedIndex<T> Cached<TOwner, TPolicy>(TOwner owner, TPolicy policy, Func<KeyedIndex<T>> build) where TOwner : class where TPolicy : notnull
        => Cache<TOwner, TPolicy>.s_indexes.GetValue(owner, static _ => new FastConcurrentLru<TPolicy, KeyedIndex<T>>(capacity: 4)).GetOrAdd(policy, _ => build());

    public Seq<int> OrdersOf(Key key) => _orders.TryGetValue(key, out Seq<int> orders) ? orders : [];

    public Seq<KeyedEntry<T>> Query(Option<SKRect> region, HashSet<Key> kept)
        => region.Filter(SpatialIndex.Finite).Map(rect => {
            Seq<KeyedEntry<T>> windowed = _spatial.Query(rect);
            return _unbounded.IsEmpty && kept.IsEmpty
                ? windowed
                : toSeq((windowed + _unbounded + toSeq(kept).Bind(key => OrdersOf(key).Map(order => Entries[order])))
                    .DistinctBy(static entry => entry.Order).OrderBy(static entry => entry.Order)).Strict();
        }).IfNone(Entries);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SpatialIndex {
    internal const int TreeThreshold = 24;

    public static bool Finite(SKRect rect)
        => float.IsFinite(rect.Left) && float.IsFinite(rect.Top) && float.IsFinite(rect.Right) && float.IsFinite(rect.Bottom)
            && float.IsFinite(rect.Width) && float.IsFinite(rect.Height);

    public static SpatialIndex<T> Of<T>(Seq<(SKRect Bounds, T Item)> items) where T : notnull => new(items);
}
