using System.ComponentModel;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class SpatialIndex<T> where T : notnull {
    private readonly record struct Entry(Envelope Box, SKRect Bounds, T Item, int Order);

    private sealed class BoxDistance : IItemDistance<Envelope, Entry> {
        public double Distance(IBoundable<Envelope, Entry> item1, IBoundable<Envelope, Entry> item2) => item1.Bounds.Distance(item2.Bounds);
    }

    private static readonly BoxDistance s_distance = new();

    private readonly ImmutableArray<Entry> _entries;
    private readonly Option<STRtree<Entry>> _tree;

    internal SpatialIndex(Seq<(SKRect Bounds, T Item)> items) {
        _entries = [.. items.Map(static (item, order) => (item.Bounds, item.Item, Order: order)).Filter(static held => SpatialIndex.Finite(held.Bounds))
            .Map(static held => new Entry(BoxOf(held.Bounds), held.Bounds.Standardized, held.Item, held.Order))];
        _tree = Some(_entries).Filter(static held => held.Length > SpatialIndex.TreeThreshold).Map(static held => {
            STRtree<Entry> tree = new();
            toSeq(held).Iter(entry => tree.Insert(entry.Box, entry));
            tree.Build();
            return tree;
        });
    }

    public int Count => _entries.Length;

    public Seq<T> Query(SKPoint point) => Figure.Placeable(point) ? Within(BoxOf(point, 0d)).Map(static entry => entry.Item) : [];

    public Seq<T> Query(SKRect region) => QueryEntries(region).Map(static entry => entry.Item);

    [Description("Items that touch the region, with their box and their place in the order they were given")]
    public Seq<(SKRect Bounds, T Item, int Order)> QueryEntries(SKRect region)
        => SpatialIndex.Finite(region) ? Within(BoxOf(region)).Map(static entry => (entry.Bounds, entry.Item, entry.Order)) : [];

    private Seq<Entry> Within(Envelope region)
        => _tree.Match(
            Some: tree => toSeq(tree.Query(region).OrderBy(static entry => entry.Order)).Strict(),
            None: () => toSeq(_entries.Where(entry => entry.Box.Intersects(region))));

    public bool Overlaps(SKRect region) {
        SKRect box = region.Standardized;
        return box is { Width: > 0f, Height: > 0f } && SpatialIndex.Finite(box)
            && _tree.Match(Some: tree => tree.Query(BoxOf(box)).Any(Intersects), None: () => _entries.Any(Intersects));

        bool Intersects(Entry entry) => entry.Bounds is { Width: > 0f, Height: > 0f } bounds && bounds.IntersectsWith(box);
    }

    public Option<T> Nearest(SKPoint point, float maxDistance = float.PositiveInfinity) {
        return Count > 0 && Figure.Placeable(point) && maxDistance >= 0f ? Search() : None;

        Option<T> Search() {
            Envelope probe = BoxOf(point, 0d);
            double nearest = _tree.Match(Some: tree => tree.NearestNeighbour(probe, item: default, s_distance).Box.Distance(probe), None: () => _entries.Min(entry => entry.Box.Distance(probe)));
            return nearest <= maxDistance
                ? Within(BoxOf(point, nearest)).Filter(entry => entry.Box.Distance(probe) == nearest).Last.Map(static entry => entry.Item) : None;
        }
    }

    private static Envelope BoxOf(SKRect rect) => new(rect.Left, rect.Right, rect.Top, rect.Bottom);

    private static Envelope BoxOf(SKPoint point, double reach)
        => new(double.BitDecrement(point.X - reach), double.BitIncrement(point.X + reach), double.BitDecrement(point.Y - reach), double.BitIncrement(point.Y + reach));
}

public readonly record struct KeyedEntry<T>(Key Key, T Item, int Order) where T : notnull;

public sealed class KeyedIndex<T> where T : notnull {
    private static class Cache<TOwner, TPolicy> where TOwner : class where TPolicy : notnull {
        internal static readonly DerivedCache<TOwner, TPolicy, KeyedIndex<T>> s_indexes = new(capacity: 4);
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
        => Cache<TOwner, TPolicy>.s_indexes.GetOrAdd(owner, policy, (_, _) => build());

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
