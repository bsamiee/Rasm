using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Layout;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct SpatialEntry<T>(SKRect Bounds, T Item, int Order) where T : notnull;

public sealed class SpatialIndex<T> where T : notnull {
    private static readonly EnvelopeDistance s_distance = new();

    private readonly ImmutableArray<(Envelope Bounds, SpatialEntry<T> Entry)> _entries;
    private readonly Option<STRtree<SpatialEntry<T>>> _tree;

    internal SpatialIndex(Seq<(SKRect Bounds, T Item)> items) {
        _entries = [.. items.Map(static (item, order) => new SpatialEntry<T>(item.Bounds, item.Item, order))
            .Filter(static entry => Finite(entry.Bounds))
            .Map(static entry => (EnvelopeOf(entry.Bounds), entry with { Bounds = entry.Bounds.Standardized }))];
        _tree = _entries.Length <= SpatialIndex.TreeThreshold ? None : Some(Build(_entries));
    }

    public int Count => _entries.Length;

    public Seq<T> Query(SKPoint point) => QueryEntries(point).Map(static entry => entry.Item);

    public Seq<T> Query(SKRect region) => QueryEntries(region).Map(static entry => entry.Item);

    public Seq<SpatialEntry<T>> QueryEntries(SKPoint point)
        => float.IsFinite(point.X) && float.IsFinite(point.Y) ? QueryEntries(new Envelope(point.X, point.X, point.Y, point.Y)) : [];

    public Seq<SpatialEntry<T>> QueryEntries(SKRect region) => Finite(region) ? QueryEntries(EnvelopeOf(region)) : [];

    public Option<T> Nearest(SKPoint point, float maxDistance = float.PositiveInfinity) {
        Envelope probe = new(point.X, point.X, point.Y, point.Y);
        return Count > 0 && float.IsFinite(point.X) && float.IsFinite(point.Y) && maxDistance >= 0f
            ? _tree.Match(
                Some: tree => {
                    SpatialEntry<T> first = tree.NearestNeighbour(probe, item: default, s_distance);
                    double distance = EnvelopeOf(first.Bounds).Distance(probe);
                    return distance <= maxDistance
                        ? toSeq(tree.Query(new Envelope(
                                double.BitDecrement(point.X - distance), double.BitIncrement(point.X + distance),
                                double.BitDecrement(point.Y - distance), double.BitIncrement(point.Y + distance)))
                            .Where(entry => EnvelopeOf(entry.Bounds).Distance(probe) == distance)
                            .MaxItemsBy(static entry => entry.Order)).Head.Map(static entry => entry.Item)
                        : None;
                },
                None: () => Some(_entries.Select(entry => (entry.Entry, Distance: entry.Bounds.Distance(probe)))
                        .MinBy(static entry => (entry.Distance, -entry.Entry.Order)))
                    .Filter(entry => entry.Distance <= maxDistance).Map(static entry => entry.Entry.Item))
            : None;
    }

    private static STRtree<SpatialEntry<T>> Build(ImmutableArray<(Envelope Bounds, SpatialEntry<T> Entry)> entries) {
        STRtree<SpatialEntry<T>> tree = new();
        toSeq(entries).Iter(entry => tree.Insert(entry.Bounds, entry.Entry));
        tree.Build();
        return tree;
    }

    private Seq<SpatialEntry<T>> QueryEntries(Envelope region)
        => _tree.Match(
            Some: tree => toSeq(tree.Query(region).OrderBy(static entry => entry.Order)).Strict(),
            None: () => toSeq(from item in _entries where item.Bounds.Intersects(region) select item.Entry));

    private static bool Finite(SKRect rect)
        => float.IsFinite(rect.Left) && float.IsFinite(rect.Top) && float.IsFinite(rect.Right) && float.IsFinite(rect.Bottom);

    private static Envelope EnvelopeOf(SKRect rect) => new(rect.Left, rect.Right, rect.Top, rect.Bottom);

    private sealed class EnvelopeDistance : IItemDistance<Envelope, SpatialEntry<T>> {
        public double Distance(IBoundable<Envelope, SpatialEntry<T>> item1, IBoundable<Envelope, SpatialEntry<T>> item2)
            => item1.Bounds.Distance(item2.Bounds);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SpatialIndex {
    internal const int TreeThreshold = 24;

    public static SpatialIndex<T> Of<T>(Seq<(SKRect Bounds, T Item)> items) where T : notnull => new(items);
}
