using System.Collections.Generic;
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
            within: static (distance, within) => Planted(within.Items)
                .Bind(tree => Collected(tree.Count > 0, found => tree.SearchOverlaps(distance, found, tag: null), static found => (A: found.Id, B: found.IdB))),
            between: static (distance, between) => from a in Planted(between.A)
                                                   from b in Planted(between.B)
                                                   from pairs in Collected(a.Count > 0 && b.Count > 0, found => RTree.SearchOverlaps(a, b, distance, found), static found => (A: found.Id, B: found.IdB))
                                                   select pairs).Bracket();

    public static IO<Seq<Seq<int>>> Within(Seq<BoundingBox> items, Seq<SearchRegion> queries)
        => Planted(items).Bind(tree => Products.Each(queries.Map(query => query.Switch(
            tree,
            boundingBox: static (held, box) => Collected(held.Count > 0, found => held.Search(box, found), static found => found.Id),
            sphere: static (held, sphere) => Collected(held.Count > 0, found => held.Search(sphere, found), static found => found.Id))))).Bracket();

    private static IO<RTree> Planted(Seq<BoundingBox> boxes)
        => from tree in use(static () => new RTree())
           from planted in IO.lift(env => Products.Each(boxes, (box, index) => {
               env.Token.ThrowIfCancellationRequested();
               return Fault.Unless(tree.Insert(box, index), RhinoReason.Declined, box, index);
           }))
           select tree;

    private static IO<Seq<T>> Collected<T>(bool planted, Func<EventHandler<RTreeEventArgs>, bool> search, Func<RTreeEventArgs, T> row)
        => IO.lift(env => {
            List<T> rows = [];
            bool searched = search((_, found) => {
                rows.Add(row(found));
                found.Cancel = env.Token.IsCancellationRequested;
            });
            env.Token.ThrowIfCancellationRequested();
            return Fault.Unless(searched || !planted, RhinoReason.Declined, rows.Count).Map(_ => toSeq(rows).Strict());
        });

    // --- [CURVES]

    public static IO<Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)>> Overlapping(
        Tolerances tolerances, Seq<GeometryBase> objects, Plane plane, bool wholeCurves, Seq<GeometryBase> locked, bool lockedExclusive)
        => from answered in IO.lift(() => (
            Indices: GeometryBase.GetOverlaps(objects, plane, tolerances.Absolute, wholeCurves, locked, lockedExclusive, out bool[] entire, out ComponentIndex[][] removed, out Curve[] replacements),
            Entire: entire, Removed: removed, Replacements: replacements))
           from indices in IO.lift(Conversions.Required(answered.Indices, subject: nameof(GeometryBase.GetOverlaps)))
           from replacements in Products.Transfer(toSeq(indices).Map((_, at) => Products.Maybe(() => answered.Replacements[at])))
           select replacements.Map((replacement, at) => (Object: indices[at], Entire: answered.Entire[at], Removed: toSeq(answered.Removed[at]), Replacement: replacement)).Strict();
}
