using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union SearchPoints(Seq<Point3d>, PointCloud);

public enum DuplicateExtent {
    WholeCurves = (int)rhino_overlap_mode.whole_curves,
    Segments = (int)rhino_overlap_mode.segments,
    Partial = (int)rhino_overlap_mode.partial,
}

public sealed record DuplicateShapes(Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)> Changes) : Shapes {
    public override Seq<GeometryBase> Geometry => [.. Changes.Choose(static change => change.Replacement)];
}

public sealed record Duplicates(Plane Plane) : IOperation<Seq<GeometryBase>, DuplicateShapes> {
    private sealed record Change(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement);

    public DuplicateExtent Extent { get; init; }

    public Seq<GeometryBase> Locked { get; init; }

    public bool LockedExclusive { get; init; }

    public IO<DuplicateShapes> Run(Conditions conditions, Seq<GeometryBase> objects)
        => Calls.OnGeometry(objects + Locked, (
            from extent in IO.lift(Conversions.Known(Extent))
            from plane in IO.lift(Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane))
            from token in cancelToken
            from result in IO.lift(static () => Native.Available).Bind(native => native
                ? Scopes.Captured(IO.lift(() => Read(conditions.Tolerances, objects, token)), static rows => rows.Choose(static row => row.Replacement).AsEnumerable())
                : extent is DuplicateExtent.Partial
                    ? IO.fail<Seq<Change>>(Fault.Of(RhinoReason.Unavailable, extent))
                    : Managed(conditions.Tolerances, objects))
            from completed in token.Active
            from changes in IO.lift(() => Calls.Each(result, (row, _) =>
                (Conversions.Within(row.Object, objects.Count), row.Replacement.Traverse(curve => Calls.Validated<Curve>(curve, row.Object)).As())
                    .Apply((_, curve) => (row.Object, row.Entire, row.Removed, curve)).As()))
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
           select toSeq(replacements).Map((replacement, at) => new Change(indices[at], entire[at], Conversions.Rows(removed[at]), Optional(replacement))).Strict();

    private unsafe Fin<Seq<Change>> Read(Tolerances tolerances, Seq<GeometryBase> objects, CancellationToken token) {
        nint[] pieces = [.. objects.Map(static piece => Interop.NativeGeometryConstPointer(piece))];
        nint[] locked = [.. Locked.Map(static piece => Interop.NativeGeometryConstPointer(piece))];
        return Native.Cancelable(cancellation => Native.GeometryRows<rhino_overlap_fate, Change>(
            (Extent, objects.Count), static (fate, geometry) => geometry.Traverse(value => Calls.Validated<Curve>(value, fate.@object)).As()
                .Map(curve => new Change(fate.@object, fate.entire,
                    LanguageExt.Seq.createRange(new ReadOnlySpan<ComponentIndex>(fate.segments, checked((int)fate.segment_count))), curve)),
            fates => {
                fixed (nint* first = pieces)
                fixed (nint* held = locked) {
                    rhino_overlap options = new() {
                        plane = Plane,
                        tolerance = tolerances.Absolute,
                        locked = (ON_Geometry**)held,
                        locked_count = (nuint)locked.Length,
                        mode = (rhino_overlap_mode)Extent,
                        locked_alone = LockedExclusive,
                        cancellation = cancellation,
                    };
                    return ModelingNative.rhino_overlaps_read((ON_Geometry**)first, (nuint)pieces.Length, &options, *fates);
                }
            }, objects, Locked), token).BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SpatialSearch {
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

    [Description("Boxes that reach each region. A sphere is held to its own shape, any other geometry to its box")]
    public static IO<Seq<Seq<int>>> Within(Seq<BoundingBox> boxes, Seq<Operand> regions)
        => Planted(boxes).Bind(tree => Calls.Each(regions.Map((region, index) => region switch {
            Sphere sphere => Collected(tree.Count > 0, found => tree.Search(sphere, found), static found => found.Id),
            BoundingBox box => Boxed(tree, box),
            GeometryBase shape => IO.lift(() => shape.GetBoundingBox(accurate: true)).Bind(box => Boxed(tree, box)),
            Seq<GeometryBase> or Plane or Line or Circle or Arc or Cylinder or Box or null => IO.fail<Seq<int>>(Fault.Of(RhinoReason.Unsupported, region.Value, index)),
        }))).Bracket();

    public static IO<Seq<Seq<int>>> Within(SearchPoints points, Seq<Point3d> queries, double distance)
        => Neighbors(points, queries, distance, _ => distance is >= 0d and < double.PositiveInfinity,
            (held, needles) => RTree.Point3dClosestPoints(held, needles, distance), (cloud, needles) => RTree.PointCloudClosestPoints(cloud, needles, distance));

    public static IO<Seq<Seq<int>>> Nearest(SearchPoints points, Seq<Point3d> queries, int count)
        => Neighbors(points, queries, count, available => count >= 1 && count <= available,
            (held, needles) => RTree.Point3dKNeighbors(held, needles, count), (cloud, needles) => RTree.PointCloudKNeighbors(cloud, needles, count));

    private static IO<Seq<Seq<int>>> Neighbors<TLimit>(SearchPoints points, Seq<Point3d> queries, TLimit limit, Func<int, bool> allowed,
        Func<Seq<Point3d>, IEnumerable<Point3d>, IEnumerable<int[]>> among, Func<PointCloud, IEnumerable<Point3d>, IEnumerable<int[]>> inside)
        => Calls.OnGeometry(points is PointCloud source ? [source] : [], IO.lift(Fin<Seq<Seq<int>>> (EnvIO environment) => {
            int available = points switch { PointCloud cloud => cloud.Count, Seq<Point3d> held => held.Count, null => 0 };
            IEnumerable<Point3d> needles = Enumerable.TakeWhile(queries, _ => !environment.Token.IsCancellationRequested);
            return !allowed(available) ? Fault.Of(RhinoReason.OutOfRange, (limit, available)) : points switch {
                _ when available is 0 || queries.IsEmpty => Rows(needles.Select(static _ => System.Array.Empty<int>())),
                Seq<Point3d> held => Rows(among(held, needles)),
                PointCloud cloud => Rows(inside(cloud, needles)),
                null => Fault.Of(RhinoReason.Missing, nameof(SearchPoints)),
            };

            Fin<Seq<Seq<int>>> Rows(IEnumerable<int[]> found) {
                using IDisposable? tree = found as IDisposable;
                Seq<Seq<int>> rows = toSeq(found.Select(static row => toSeq(row))).Strict();
                return environment.Token.IsCancellationRequested ? Errors.Cancelled
                    : rows.Count == queries.Count ? rows
                    : Fault.Of(RhinoReason.Mismatched, (queries.Count, rows.Count));
            }
        }));

    private static IO<Seq<int>> Boxed(RTree tree, BoundingBox box) => Collected(tree.Count > 0, found => tree.Search(box, found), static found => found.Id);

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
