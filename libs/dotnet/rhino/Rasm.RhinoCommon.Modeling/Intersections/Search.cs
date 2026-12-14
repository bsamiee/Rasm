using Rasm.Geometry;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

[AdHocUnion<BoundingBox, Sphere>(SkipToString = true, SkipEqualityComparison = true, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SearchRegion;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Search {

    // --- [BOXES]

    public static IO<Seq<(int A, int B)>> Overlaps(Sets<BoundingBox> boxes, double tolerance)
        => boxes.Switch(
            tolerance,
            within: static (distance, within) => from items in IO.lift(() => Bounded(within.Items))
                                                 from pairs in Paired(items, items, distance)
                                                 select pairs.Filter(static pair => pair.B > pair.A).Strict(),
            between: static (distance, between) => from a in IO.lift(() => Bounded(between.A))
                                                   from b in IO.lift(() => Bounded(between.B))
                                                   from pairs in Paired(a, b, distance)
                                                   select pairs);

    public static IO<Seq<Seq<int>>> Within(Seq<BoundingBox> items, Seq<SearchRegion> queries)
        => from bounds in IO.lift(() => Bounded(items))
           from regions in IO.lift(() => Products.Each(queries, static (query, index) => query.Switch(
               index,
               boundingBox: static (at, box) => Bounded(box, at).Map(static region => (Region: region, Reach: 0d)),
               sphere: static (at, sphere) => Bounded(new BoundingBox(sphere.Center, sphere.Center), at).Map(region => (Region: region, Reach: sphere.Radius)))))
           from found in Found(bounds, regions)
           select toSeq(found);

    private static IO<Seq<(int A, int B)>> Paired(Seq<Bounds> a, Seq<Bounds> b, double distance)
        => Found(b, a.Map(region => (Region: region, Reach: distance)).Strict())
            .Map(static rows => toSeq(rows.SelectMany(static (found, index) => found.Map(other => (A: index, B: other)))).Strict());

    private static IO<Seq<int>[]> Found(Seq<Bounds> items, Seq<(Bounds Region, double Reach)> queries)
        => IO.lift(env => {
            BoundsTree tree = new(items);
            Seq<int>[] found = new Seq<int>[queries.Count];
            _ = Parallel.For(0, found.Length, new ParallelOptions { CancellationToken = env.Token }, index => found[index] = tree.Within(queries[index].Region, queries[index].Reach));
            return found;
        });

    private static Fin<Seq<Bounds>> Bounded(Seq<BoundingBox> boxes) => Products.Each(boxes, Bounded);

    private static Fin<Bounds> Bounded(BoundingBox box, int index) => box.IsValid ? box.ToBounds() : Fault.Of(RhinoReason.Invalid, box, index);

    // --- [CURVES]

    public static IO<Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)>> Overlapping(
        Tolerances tolerances, Seq<GeometryBase> objects, Plane plane, bool wholeCurves, Seq<GeometryBase> locked, bool lockedExclusive)
        => from answered in IO.lift(() => (
            Indices: GeometryBase.GetOverlaps(objects, plane, tolerances.Absolute, wholeCurves, locked, lockedExclusive, out bool[] entire, out ComponentIndex[][] removed, out Curve[] replacements),
            Entire: entire, Removed: removed, Replacements: replacements))
           from indices in IO.lift(Conversions.Required(answered.Indices, subject: nameof(GeometryBase.GetOverlaps)))
           from replacements in Products.Each(toSeq(indices).Map((_, at) => Products.Maybe(() => answered.Replacements[at])))
           select replacements.Map((replacement, at) => (Object: indices[at], Entire: answered.Entire[at], Removed: toSeq(answered.Removed[at]), Replacement: replacement)).Strict();
}
