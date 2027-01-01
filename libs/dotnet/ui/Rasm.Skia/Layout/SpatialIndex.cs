using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Rendering;
using SkiaSharp;
using SuperLinq;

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
        _entries = [.. items.Map(static (item, order) => (item.Bounds, item.Item, Order: order)).Filter(static held => Figure.Placeable(held.Bounds))
            .Map(static held => new Entry(BoxOf(held.Bounds), held.Bounds.Standardized, held.Item, held.Order))];
        _tree = Some(_entries).Filter(static held => held.Length > SpatialIndex.TreeThreshold).Map(static held => {
            STRtree<Entry> tree = new();
            foreach (Entry entry in held)
                tree.Insert(entry.Box, entry);
            tree.Build();
            return tree;
        });
    }

    public int Count => _entries.Length;

    public Seq<T> Query(SKPoint point) => Figure.Placeable(point) ? Within(BoxOf(point, 0d)).Map(static entry => entry.Item) : [];
    public Seq<T> Query(SKRect region) => QueryEntries(region).Map(static entry => entry.Item);

    public Seq<(SKRect Bounds, T Item, int Order)> QueryEntries(SKRect region)
        => Figure.Placeable(region) ? Within(BoxOf(region)).Map(static entry => (entry.Bounds, entry.Item, entry.Order)) : [];

    public bool Overlaps(SKRect region) {
        SKRect box = region.Standardized;
        return Figure.HasArea(box) && _tree.Match(Some: tree => tree.Query(BoxOf(box)).Any(Intersects), None: () => _entries.Any(Intersects));

        bool Intersects(Entry entry) => entry.Bounds is { Width: > 0f, Height: > 0f } bounds && bounds.IntersectsWith(box);
    }

    public Option<T> Nearest(SKPoint point, float maxDistance = float.PositiveInfinity) {
        return Count > 0 && Figure.Placeable(point) && maxDistance >= 0f ? Search(BoxOf(point, 0d)) : None;

        Option<T> Search(Envelope probe) {
            Entry found = _tree.Match(Some: tree => tree.NearestNeighbour(probe, item: default, s_distance),
                None: () => _entries.MinBy(entry => (entry.Box.Distance(probe), -entry.Order)));
            double nearest = found.Box.Distance(probe);
            return nearest <= maxDistance ? Some(_tree.Fold(found, (seed, tree) => tree.Query(BoxOf(point, nearest))
                .Aggregate(seed, (top, entry) => entry.Order > top.Order && entry.Box.Distance(probe) == nearest ? entry : top)).Item) : None;
        }
    }

    private Seq<Entry> Within(Envelope region)
        => _tree.Match(
            Some: tree => toSeq(tree.Query(region).OrderBy(static entry => entry.Order)).Strict(),
            None: () => toSeq(_entries.Where(entry => entry.Box.Intersects(region))));

    private static Envelope BoxOf(SKRect rect) => new(rect.Left, rect.Right, rect.Top, rect.Bottom);

    private static Envelope BoxOf(SKPoint point, double reach)
        => new(double.BitDecrement(point.X - reach), double.BitIncrement(point.X + reach), double.BitDecrement(point.Y - reach), double.BitIncrement(point.Y + reach));
}

public readonly record struct KeyedEntry<T>(Key Key, T Item, int Order) where T : notnull;

public sealed class KeyedIndex<T> where T : notnull {
    private readonly SpatialIndex<KeyedEntry<T>> _spatial;
    private readonly Seq<KeyedEntry<T>> _unbounded;
    private readonly FrozenDictionary<Key, Seq<int>> _orders;

    public Seq<KeyedEntry<T>> Entries { get; }

    public KeyedIndex(Seq<T> items, Func<T, Key> identity, Func<T, Option<SKRect>> bounds) {
        Seq<(KeyedEntry<T> Entry, Option<SKRect> Bounds)> built = items.Map((item, order) =>
            (new KeyedEntry<T>(identity(item), item, order), bounds(item).Filter(Figure.Placeable))).Strict();
        Entries = built.Map(static held => held.Entry).Strict();
        _spatial = SpatialIndex.Of(built.Choose(static held => held.Bounds.Map(box => (box, held.Entry))));
        _unbounded = built.Filter(static held => held.Bounds.IsNone).Map(static held => held.Entry).Strict();
        _orders = Entries.GroupBy(static entry => entry.Key)
            .ToFrozenDictionary(static group => group.Key, static group => toSeq(group.Select(static entry => entry.Order)).Strict());
    }

    public Seq<int> OrdersOf(Key key) => _orders.TryGetValue(key, out Seq<int> orders) ? orders : [];

    public Seq<KeyedEntry<T>> Query(Option<SKRect> region, HashSet<Key> kept)
        => region.Filter(Figure.Placeable).Map(rect => {
            Seq<KeyedEntry<T>> windowed = _spatial.Query(rect);
            return _unbounded.IsEmpty && kept.IsEmpty
                ? windowed
                : toSeq(windowed.SortedMergeBy(static entry => entry.Order, _unbounded, toSeq(kept).Bind(OrdersOf).Order().Select(index => Entries[index]))
                    .DistinctUntilChanged(static entry => entry.Order)).Strict();
        }).IfNone(Entries);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SpatialIndex {
    private static class Cache<TOwner, TPolicy, T> where TOwner : class where TPolicy : notnull where T : notnull {
        internal static readonly DerivedCache<TOwner, TPolicy, KeyedIndex<T>> s_indexes = new(capacity: 4);
    }

    internal const int TreeThreshold = 24;

    public static KeyedIndex<T> Cached<TOwner, TPolicy, T>(TOwner owner, TPolicy policy, Func<KeyedIndex<T>> build)
        where TOwner : class where TPolicy : notnull where T : notnull
        => Cache<TOwner, TPolicy, T>.s_indexes.GetOrAdd(owner, policy, (_, _) => build());

    public static SpatialIndex<T> Of<T>(Seq<(SKRect Bounds, T Item)> items) where T : notnull => new(items);
}
