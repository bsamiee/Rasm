using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Bounds {
    private Bounds(Vector3D<double> min, Vector3D<double> max) => (Min, Max) = (min, max);
    public Vector3D<double> Min { get; }
    public Vector3D<double> Max { get; }
    public Vector3D<double> Center => (Min / 2d) + (Max / 2d);

    public Bounds Union(Bounds other) => new(Min.Lower(other.Min), Max.Upper(other.Max));
    public Option<Bounds> Intersection(Bounds other) => Validated(Min.Upper(other.Min), Max.Lower(other.Max)).ToOption();
    public Fin<Bounds> Inflated(double amount) => Validated(Min - new Vector3D<double>(amount, amount, amount), Max + new Vector3D<double>(amount, amount, amount));
    public double Distance(Vector3D<double> point) => (Min - point).Upper(point - Max).Upper(default).Norm;
    public double Distance(in Bounds other) => (Min - other.Max).Upper(other.Min - Max).Upper(default).Norm;

    public Fin<Bounds> Transformed(AffineMap map) {
        (Vector3D<double> low, Vector3D<double> high) = Seq((Start: map.X * Min.X, End: map.X * Max.X), (Start: map.Y * Min.Y, End: map.Y * Max.Y), (Start: map.Z * Min.Z, End: map.Z * Max.Z))
            .Fold((Low: map.Translation, High: map.Translation), static (swept, axis) => (swept.Low + axis.Start.Lower(axis.End), swept.High + axis.Start.Upper(axis.End)));
        return Validated(low, high);
    }

    public static Fin<Bounds> Validated(Vector3D<double> min, Vector3D<double> max)
        => (Fault.Unless(min.IsFinite && max.IsFinite, GeometryReason.Range, (min, max)), Fault.Unless(min.X <= max.X && min.Y <= max.Y && min.Z <= max.Z, GeometryReason.Order, (min, max)))
            .Apply((_, _) => new Bounds(min, max)).As();
}

// --- [SERVICES] ------------------------------------------------------------------------

internal interface IBoundsMeasure {
    public double At(int item, Vector3D<double> point);
}

public sealed class BoundsTree(Seq<Bounds> items) {
    private readonly ImmutableArray<Node> _nodes = items.IsEmpty ? [] : Packed(Tiled(items));

    private readonly record struct Node(Bounds Bounds, int Item);

    // --- [QUERIES]

    public Seq<int> Within(Bounds region, double reach) {
        using SpanOwner<int> found = SpanOwner<int>.Allocate((_nodes.Length + 1) / 2);
        return _nodes.IsEmpty ? [] : toSeq(found.Span[..Gathered(_nodes.AsSpan(), in region, reach, found.Span, count: 0)].ToArray());
    }

    internal double Least<TMeasure>(Vector3D<double> point, double seed, TMeasure measure) where TMeasure : struct, IBoundsMeasure
        => _nodes.IsEmpty ? seed : Least(_nodes.AsSpan(), _nodes[0].Bounds.Distance(point), point, seed, measure);

    private static int Gathered(ReadOnlySpan<Node> nodes, in Bounds region, double reach, Span<int> found, int count)
        => nodes[0].Bounds.Distance(in region) <= reach
            ? nodes.Length is 1
                ? Placed(found, count, nodes[0].Item)
                : Gathered(nodes[Far(nodes.Length)..], in region, reach, found, Gathered(nodes[1..Far(nodes.Length)], in region, reach, found, count))
            : count;

    private static int Placed(Span<int> found, int count, int item) {
        found[count] = item;
        return count + 1;
    }

    private static double Least<TMeasure>(ReadOnlySpan<Node> nodes, double gap, Vector3D<double> point, double best, TMeasure measure) where TMeasure : struct, IBoundsMeasure
        => gap > 0d && gap >= best ? best
            : nodes.Length is 1 ? double.Min(best, measure.At(nodes[0].Item, point))
            : Nearer(nodes[1..Far(nodes.Length)], nodes[Far(nodes.Length)..], point, best, measure);

    private static double Nearer<TMeasure>(ReadOnlySpan<Node> near, ReadOnlySpan<Node> far, Vector3D<double> point, double best, TMeasure measure) where TMeasure : struct, IBoundsMeasure {
        (double nearGap, double farGap) = (near[0].Bounds.Distance(point), far[0].Bounds.Distance(point));
        return nearGap <= farGap
            ? Least(far, farGap, point, Least(near, nearGap, point, best, measure), measure)
            : Least(near, nearGap, point, Least(far, farGap, point, best, measure), measure);
    }

    // --- [LAYOUT]

    private static ReadOnlySpan<Node> Tiled(Seq<Bounds> items) {
        int run = (int)double.Ceiling(double.Cbrt(items.Count));
        return items.Map(static (bounds, item) => new Node(bounds, item))
            .OrderBy(static leaf => leaf.Bounds.Center.X).Chunk(run * run)
            .SelectMany(slab => slab.OrderBy(static leaf => leaf.Bounds.Center.Y).Chunk(run))
            .SelectMany(static column => column.OrderBy(static leaf => leaf.Bounds.Center.Z)).ToArray();
    }

    private static ImmutableArray<Node> Packed(ReadOnlySpan<Node> leaves) {
        Node[] nodes = new Node[(2 * leaves.Length) - 1];
        _ = Filled(nodes, leaves);
        return ImmutableCollectionsMarshal.AsImmutableArray(nodes);
    }

    private static Bounds Filled(Span<Node> nodes, ReadOnlySpan<Node> leaves)
        => (nodes[0] = leaves.Length is 1
            ? leaves[0]
            : new Node(Filled(nodes[1..], leaves[..(leaves.Length / 2)]).Union(Filled(nodes[(leaves.Length / 2 * 2)..], leaves[(leaves.Length / 2)..])), Item: -1)).Bounds;

    private static int Far(int nodes) => (nodes + 1) / 4 * 2;
}
