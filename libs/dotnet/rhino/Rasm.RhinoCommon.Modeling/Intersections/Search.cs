using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union SearchRegion(BoundingBox, Sphere);

public readonly union SearchPoints(Seq<Point3d>, PointCloud);

public closed record Proximity {
    public sealed record Nearest([property: Range(1, int.MaxValue)] int Count) : Proximity;

    public sealed record Radius([property: Range(0d, double.MaxValue)] double Distance) : Proximity;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Search {
    public static IO<Seq<(int First, int Second)>> Overlaps(Seq<BoundingBox> boxes, double distance, Option<Seq<BoundingBox>> against = default)
        => (from valid in IO.lift(Fault.Unless(distance is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, distance))
            from tree in Planted(boxes)
            from other in against.Traverse(Planted).As()
            from pairs in Collected(tree.Count > 0 && other.ForAll(static held => held.Count > 0),
                found => other.Match(
                    Some: held => RTree.SearchOverlaps(tree, held, distance, found),
                    None: () => tree.SearchOverlaps(distance, found, tag: null)),
                static found => (First: found.Id, Second: found.IdB))
            select pairs).Bracket();

    public static IO<Seq<Seq<int>>> Within(Seq<BoundingBox> boxes, Seq<SearchRegion> regions)
        => Planted(boxes).Bind(tree => Calls.Each(regions.Map((region, index) => region switch {
            BoundingBox box => Collected(tree.Count > 0, found => tree.Search(box, found), static found => found.Id),
            Sphere sphere => Collected(tree.Count > 0, found => tree.Search(sphere, found), static found => found.Id),
            null => IO.fail<Seq<int>>(Fault.Of(RhinoReason.Missing, nameof(SearchRegion), index)),
        }))).Bracket();

    public static IO<Seq<Seq<int>>> Neighbors(SearchPoints points, Seq<Point3d> queries, Proximity proximity)
        => points is null ? IO.fail<Seq<Seq<int>>>(Fault.Of(RhinoReason.Missing, nameof(SearchPoints))) : Calls.OnGeometry(points is PointCloud source ? [source] : [],
            IO.lift(Fin<Seq<Seq<int>>> (EnvIO environment) => {
                Fin<Seq<Seq<int>>> Rows(IEnumerable<int[]> found) {
                    using IDisposable? tree = found as IDisposable;
                    Seq<Seq<int>> rows = toSeq(found.Select(static row => toSeq(row))).Strict();
                    return environment.Token.IsCancellationRequested ? Errors.Cancelled
                        : rows.Count == queries.Count ? rows
                        : Fault.Of(RhinoReason.Mismatched, (queries.Count, rows.Count));
                }

                int available = points switch { PointCloud cloud => cloud.Count, Seq<Point3d> held => held.Count };
                IEnumerable<Point3d> needles = Enumerable.TakeWhile(queries, _ => !environment.Token.IsCancellationRequested);
                return (points, proximity) switch {
                    (_, Proximity.Nearest nearest) when nearest.Count < 1 || nearest.Count > available => Fault.Of(RhinoReason.OutOfRange, (nearest.Count, available)),
                    (_, Proximity.Radius radius) when radius.Distance is not (>= 0d and < double.PositiveInfinity) => Fault.Of(RhinoReason.OutOfRange, radius.Distance),
                    _ when available is 0 || queries.IsEmpty => Rows(needles.Select(static _ => System.Array.Empty<int>())),
                    (Seq<Point3d> held, Proximity.Nearest nearest) => Rows(RTree.Point3dKNeighbors(held, needles, nearest.Count)),
                    (Seq<Point3d> held, Proximity.Radius radius) => Rows(RTree.Point3dClosestPoints(held, needles, radius.Distance)),
                    (PointCloud cloud, Proximity.Nearest nearest) => Rows(RTree.PointCloudKNeighbors(cloud, needles, nearest.Count)),
                    (PointCloud cloud, Proximity.Radius radius) => Rows(RTree.PointCloudClosestPoints(cloud, needles, radius.Distance)),
                };
            }));

    private static IO<RTree> Planted(Seq<BoundingBox> boxes)
        => from tree in use(static () => new RTree())
           from token in cancelToken
           from planted in IO.lift(() => boxes.Map(static (box, index) => (Box: box, Index: index)).FoldM(unit, (_, row) => token.IsCancellationRequested
               ? Errors.Cancelled
               : Fault.Unless(tree.Insert(row.Box, row.Index), RhinoReason.Declined, row.Box, row.Index)).As())
           select tree;

    private static IO<Seq<T>> Collected<T>(bool planted, Func<EventHandler<RTreeEventArgs>, bool> search, Func<RTreeEventArgs, T> row)
        => cancelToken.Bind(token => IO.lift(Fin<Seq<T>> () => {
            List<T> rows = [];
            bool searched = !planted || search((_, found) => {
                rows.Add(row(found));
                found.Cancel = token.IsCancellationRequested;
            });
            return token.IsCancellationRequested ? Errors.Cancelled
                : searched ? toSeq(rows).Strict()
                : Fault.Of(RhinoReason.Declined, rows.Count);
        }));

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Unit> Indexed(Seq<GeometryBase> geometry, CancellationToken token)
        => toSeq(geometry.Where(static held => held is Curve or Surface or Mesh).Distinct<GeometryBase>(ReferenceEqualityComparer.Instance))
            .FoldM(unit, (_, held) => Native.Cancelable(cancellation =>
                Native.Value<byte>(held.ObjectType, _ => ModelingNative.rhino_search_tree_build((ON_Geometry*)Interop.NativeGeometryConstPointer(held), cancellation), held), token)
                .Map(static _ => unit)).As().BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error);
}
