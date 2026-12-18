using System.Collections.Generic;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;
using SkiaSharp;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct SpatialEntry<T>(SKRect Bounds, T Item, int Order) where T : notnull;

public sealed class SpatialIndex<T> where T : notnull {
    private const int TreeThreshold = 24;
    private const int NodeCapacity = 10;

    private static readonly EnvelopeDistance s_distance = new();

    private readonly SpatialEntry<T>[] _entries;
    private readonly STRtree<SpatialEntry<T>>? _tree;

    private SpatialIndex(SpatialEntry<T>[] entries, STRtree<SpatialEntry<T>>? tree) => (_entries, _tree) = (entries, tree);

    public static SpatialIndex<T> Empty { get; } = new([], null);

    public int Count => _entries.Length;

    internal static SpatialIndex<T> Build(Seq<(SKRect Bounds, T Item)> items) {
        Seq<(SKRect Bounds, T Item)> strict = items.Strict();
        if (strict.IsEmpty) return Empty;

        List<SpatialEntry<T>> valid = new(strict.Count);
        int order = 0;
        foreach ((SKRect raw, T item) in strict) {
            if (!Finite(raw)) {
                order++;
                continue;
            }
            SKRect normalized = raw.Standardized;
            valid.Add(new SpatialEntry<T>(normalized, item, order++));
        }

        if (valid.Count is 0) return Empty;
        SpatialEntry<T>[] array = [.. valid];
        if (array.Length <= TreeThreshold) return new SpatialIndex<T>(array, null);

        STRtree<SpatialEntry<T>> tree = new(NodeCapacity);
        foreach (SpatialEntry<T> entry in array)
            tree.Insert(ToEnvelope(entry.Bounds), entry);
        tree.Build();
        return new SpatialIndex<T>(array, tree);
    }

    public Seq<T> Query(SKPoint point) => QueryEntries(point).Map(static entry => entry.Item).Strict();

    public Seq<T> Query(SKRect region) => QueryEntries(region).Map(static entry => entry.Item).Strict();

    public Seq<SpatialEntry<T>> QueryEntries(SKPoint point) {
        if (_entries.Length is 0 || !float.IsFinite(point.X) || !float.IsFinite(point.Y)) return [];
        if (_tree is null) {
            List<SpatialEntry<T>> hits = [];
            foreach (SpatialEntry<T> entry in _entries)
                if (ContainsInclusive(entry.Bounds, point)) hits.Add(entry);
            return toSeq(hits);
        }

        IList<SpatialEntry<T>> candidates = _tree.Query(new Envelope(point.X, point.X, point.Y, point.Y));
        if (candidates.Count is 0) return [];
        List<SpatialEntry<T>> matched = new(candidates.Count);
        for (int i = 0; i < candidates.Count; i++) {
            SpatialEntry<T> candidate = candidates[i];
            if (ContainsInclusive(candidate.Bounds, point)) matched.Add(candidate);
        }
        matched.Sort(static (left, right) => left.Order.CompareTo(right.Order));
        return toSeq(matched);
    }

    public Seq<SpatialEntry<T>> QueryEntries(SKRect region) {
        if (_entries.Length is 0 || !Finite(region)) return [];
        SKRect normalized = region.Standardized;
        if (_tree is null) {
            List<SpatialEntry<T>> hits = [];
            foreach (SpatialEntry<T> entry in _entries)
                if (IntersectsInclusive(entry.Bounds, normalized)) hits.Add(entry);
            return toSeq(hits);
        }

        IList<SpatialEntry<T>> candidates = _tree.Query(ToEnvelope(normalized));
        if (candidates.Count is 0) return [];
        List<SpatialEntry<T>> matched = new(candidates.Count);
        for (int i = 0; i < candidates.Count; i++) {
            SpatialEntry<T> candidate = candidates[i];
            if (IntersectsInclusive(candidate.Bounds, normalized)) matched.Add(candidate);
        }
        matched.Sort(static (left, right) => left.Order.CompareTo(right.Order));
        return toSeq(matched);
    }

    public Option<T> Nearest(SKPoint point, float maxDistance = float.PositiveInfinity) {
        if (_entries.Length is 0 || !float.IsFinite(point.X) || !float.IsFinite(point.Y) || maxDistance < 0f) return None;
        if (_tree is null) {
            double bestDistance = double.IsPositiveInfinity(maxDistance) ? double.PositiveInfinity : maxDistance;
            Option<T> best = None;
            foreach (SpatialEntry<T> entry in _entries) {
                double distance = DistanceToRect(point, entry.Bounds);
                if (distance <= bestDistance) {
                    bestDistance = distance;
                    best = Some(entry.Item);
                }
            }
            return best;
        }

        Envelope probe = new(point.X, point.X, point.Y, point.Y);
        SpatialEntry<T> nearest = _tree.NearestNeighbour(probe, default, s_distance);
        return DistanceToRect(point, nearest.Bounds) <= maxDistance
            ? Some(nearest.Item)
            : None;
    }

    private static bool Finite(SKRect rect)
        => float.IsFinite(rect.Left) && float.IsFinite(rect.Top) && float.IsFinite(rect.Right) && float.IsFinite(rect.Bottom);

    private static Envelope ToEnvelope(SKRect rect) => new(rect.Left, rect.Right, rect.Top, rect.Bottom);

    private static bool ContainsInclusive(SKRect rect, SKPoint point)
        => point.X >= rect.Left && point.X <= rect.Right && point.Y >= rect.Top && point.Y <= rect.Bottom;

    private static bool IntersectsInclusive(SKRect first, SKRect second)
        => first.Left <= second.Right && first.Right >= second.Left && first.Top <= second.Bottom && first.Bottom >= second.Top;

    private static double DistanceToRect(SKPoint point, SKRect rect) {
        double dx = point.X < rect.Left ? rect.Left - point.X : point.X > rect.Right ? point.X - rect.Right : 0d;
        double dy = point.Y < rect.Top ? rect.Top - point.Y : point.Y > rect.Bottom ? point.Y - rect.Bottom : 0d;
        return double.Hypot(dx, dy);
    }

    private sealed class EnvelopeDistance : IItemDistance<Envelope, SpatialEntry<T>> {
        public double Distance(IBoundable<Envelope, SpatialEntry<T>> item1, IBoundable<Envelope, SpatialEntry<T>> item2)
            => item1.Bounds.Distance(item2.Bounds);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SpatialIndex {
    public static SpatialIndex<T> Of<T>(Seq<(SKRect Bounds, T Item)> items) where T : notnull => SpatialIndex<T>.Build(items);
}
