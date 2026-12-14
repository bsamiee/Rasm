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
            within: static (distance, within) => Planted(within.Items, (tree, _) =>
                IO.lift(() => Collected(found => tree.SearchOverlaps(distance, found, tag: null), static found => (A: found.Id, B: found.IdB)))),
            between: static (distance, between) => Planted(between.A, (treeA, _) => Planted(between.B, (treeB, _) =>
                IO.lift(() => Collected(found => RTree.SearchOverlaps(treeA, treeB, distance, found), static found => (A: found.Id, B: found.IdB))))));

    public static IO<Seq<Seq<int>>> Within(Seq<BoundingBox> items, Seq<SearchRegion> queries)
        => items.IsEmpty
            ? IO.pure(queries.Map(static _ => Seq<int>()))
            : Planted(items, (tree, token) => IO.lift(() => Products.Each(queries, (query, _) => {
                token.ThrowIfCancellationRequested();
                return query.Switch(tree,
                    boundingBox: static (held, box) => Collected(found => held.Search(box, found), static found => found.Id),
                    sphere: static (held, sphere) => Collected(found => held.Search(sphere, found), static found => found.Id));
            })));

    private static IO<T> Planted<T>(Seq<BoundingBox> boxes, Func<RTree, CancellationToken, IO<T>> body)
        => (from tree in use(static () => new RTree())
            from token in cancelToken
            from _ in IO.lift(() => {
                Seq<Error> failures = boxes.Index().Aggregate(Seq<Error>(), (held, box) => {
                    token.ThrowIfCancellationRequested();
                    return tree.Insert(box.Item, box.Index) ? held : held.Add(Fault.Of(RhinoReason.Declined, box.Item, box.Index));
                });
                return failures.IsEmpty ? Fin.Succ(unit) : Error.Many(failures);
            })
            from found in body(tree, token)
            select found).Bracket();

    private static Fin<Seq<T>> Collected<T>(Func<EventHandler<RTreeEventArgs>, bool> search, Func<RTreeEventArgs, T> row) {
        List<T> rows = [];
        return Fault.Unless(search((_, found) => rows.Add(row(found))), RhinoReason.Declined, nameof(RTree.Search))
            .Map(_ => toSeq(rows).Strict());
    }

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
