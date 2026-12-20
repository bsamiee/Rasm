using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DuplicateExtent {
    WholeCurves = (int)rhino_overlap_mode.whole_curves,
    Segments = (int)rhino_overlap_mode.segments,
    Partial = (int)rhino_overlap_mode.partial,
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly union SearchRegion(BoundingBox, Sphere);

public readonly union SearchPoints(Seq<Point3d>, PointCloud);

public closed record Proximity {
    public sealed record Nearest([property: Range(1, int.MaxValue)] int Count) : Proximity;

    public sealed record Radius([property: Range(0d, double.MaxValue)] double Distance) : Proximity;
}

public sealed record DuplicateShapes(Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)> Changes) : Shapes {
    public override Seq<GeometryBase> Geometry => [.. Changes.Choose(static change => change.Replacement)];
}

public sealed record Duplicates(Plane Plane) : IOperation<Seq<GeometryBase>, DuplicateShapes> {
    private readonly record struct Change(int Object, bool Entire, Seq<ComponentIndex> Removed, Curve? Replacement);

    public DuplicateExtent Extent { get; init; }

    public Seq<GeometryBase> Locked { get; init; }

    public bool LockedExclusive { get; init; }

    public IO<DuplicateShapes> Run(Conditions conditions, Seq<GeometryBase> objects)
        => Calls.OnGeometry(objects + Locked, (
            from extent in IO.lift(Conversions.Known(Extent))
            from plane in IO.lift(Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane))
            from token in cancelToken
            from result in IO.lift(static () => Native.Available).Bind(native => native
                ? Scopes.Captured(IO.lift(() => Read(conditions.Tolerances, objects, token)), static rows => rows.Map(static row => row.Replacement).AsEnumerable())
                : extent is DuplicateExtent.Partial
                    ? IO.fail<Seq<Change>>(Fault.Of(RhinoReason.Unavailable, extent))
                    : Managed(conditions.Tolerances, objects))
            from completed in token.Active
            from changes in Calls.Each(result.Map(row =>
                from valid in IO.lift(Conversions.Within(row.Object, objects.Count))
                from curve in Calls.Maybe(() => row.Replacement)
                select (row.Object, row.Entire, row.Removed, curve)))
            select new DuplicateShapes(changes)).BracketFail());

    private IO<Seq<Change>> Managed(Tolerances tolerances, Seq<GeometryBase> objects)
        => from answer in Scopes.Captured(() => (
                Indices: GeometryBase.GetOverlaps(objects, Plane, tolerances.Absolute, Extent is DuplicateExtent.WholeCurves, Locked, LockedExclusive,
                    out bool[] entire, out ComponentIndex[][] removed, out Curve[] replacements),
                Entire: entire, Removed: removed, Replacements: replacements), static made => made.Replacements ?? [])
           from replacements in IO.lift(Conversions.Required(answer.Replacements))
           from indices in IO.lift(Conversions.Required(answer.Indices, subject: nameof(GeometryBase.GetOverlaps)))
           from entire in IO.lift(Conversions.Required(answer.Entire))
           from removed in IO.lift(Conversions.Required(answer.Removed))
           from paired in IO.lift(Fault.Unless(indices.Length == entire.Length && indices.Length == removed.Length && indices.Length == replacements.Length,
               RhinoReason.Mismatched, (indices.Length, entire.Length, removed.Length, replacements.Length)))
           select toSeq(replacements).Map((replacement, at) => new Change(indices[at], entire[at], Conversions.Rows(removed[at]), replacement)).Strict();

    private unsafe Fin<Seq<Change>> Read(Tolerances tolerances, Seq<GeometryBase> objects, CancellationToken token) {
        using SimpleArrayGeometryPointer geometries = new(objects);
        using SimpleArrayGeometryPointer locked = new(Locked);
        return Native.Cancelable(cancellation => Native.GeometryRows<rhino_overlap_fate, Change>(
            (Extent, objects.Count), static (fate, geometry) => geometry.Traverse(value => Calls.Validated<Curve>(value, fate.@object)).As()
                .Map(curve => new Change(fate.@object, fate.entire,
                    LanguageExt.Seq.createRange(new ReadOnlySpan<ComponentIndex>(fate.segments, checked((int)fate.segment_count))), curve.ValueUnsafe())),
            fates => {
                rhino_overlap options = new() {
                    plane = Plane,
                    tolerance = tolerances.Absolute,
                    locked = Locked.IsEmpty ? null : (void*)locked.ConstPointer(),
                    mode = (rhino_overlap_mode)Extent,
                    locked_alone = LockedExclusive,
                    cancellation = cancellation,
                };
                return ModelingNative.rhino_overlaps_read_owned((void*)geometries.ConstPointer(), &options, *fates);
            }, objects, Locked, geometries, locked), token).BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Search {

    // --- [BOXES]

    public static IO<Seq<(int First, int Second)>> Overlaps(Sets<BoundingBox> boxes, double distance)
        => IO.lift(Fault.Unless(distance is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, distance)).Bind(_ => boxes switch {
            Sets<BoundingBox>.Within within => Planted(within.Items)
                .Bind(tree => Collected(tree.Count > 0, found => tree.SearchOverlaps(distance, found, tag: null), static found => (First: found.Id, Second: found.IdB))),
            Sets<BoundingBox>.Between between => from first in Planted(between.First)
                                                 from second in Planted(between.Second)
                                                 from pairs in Collected(first.Count > 0 && second.Count > 0, found => RTree.SearchOverlaps(first, second, distance, found),
                                                     static found => (First: found.Id, Second: found.IdB))
                                                 select pairs,
        }).Bracket();

    public static IO<Seq<Seq<int>>> Within(Seq<BoundingBox> boxes, Seq<SearchRegion> regions)
        => Planted(boxes).Bind(tree => Calls.Each(regions.Map((region, index) => region switch {
            BoundingBox box => Collected(tree.Count > 0, found => tree.Search(box, found), static found => found.Id),
            Sphere sphere => Collected(tree.Count > 0, found => tree.Search(sphere, found), static found => found.Id),
            null => IO.fail<Seq<int>>(Fault.Of(RhinoReason.Missing, nameof(SearchRegion), index)),
        }))).Bracket();

    // --- [POINTS]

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

    // --- [PLANTING]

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

    // --- [TREES]

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Unit> Indexed(Seq<GeometryBase> geometry, CancellationToken token)
        => toSeq(geometry.Where(static held => held is Curve or Surface or Mesh).Distinct<GeometryBase>(ReferenceEqualityComparer.Instance))
            .FoldM(unit, (_, held) => Native.Cancelable(cancellation =>
                Native.Value<byte>(held.ObjectType, _ => ModelingNative.rhino_search_tree_build((void*)Interop.NativeGeometryConstPointer(held), cancellation), held), token)
                .Map(static _ => unit)).As().BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error);
}
