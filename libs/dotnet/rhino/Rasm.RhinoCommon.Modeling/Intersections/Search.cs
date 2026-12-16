using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DuplicateExtent { WholeCurves = 0, Segments = 1, Partial = 2 }

// --- [MODELS] --------------------------------------------------------------------------

public readonly union SearchRegion(BoundingBox, Sphere);

public readonly union SearchPoints(Seq<Point3d>, PointCloud);

public closed record Proximity {
    public sealed record Nearest(int Count) : Proximity;

    public sealed record Radius(double Distance) : Proximity;
}

public sealed record Duplicates(Plane Plane) {
    public DuplicateExtent Extent { get; init; } = DuplicateExtent.WholeCurves;

    public Seq<GeometryBase> Locked { get; init; }

    public bool LockedExclusive { get; init; }

    public IO<Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)>> Run(Conditions conditions, Seq<GeometryBase> objects)
        => Products.OnGeometry(objects + Locked, IO.lift(() => (Native.Available, Extent)).Bind(state => state switch {
            (true, _) => cancelToken.Map(token => Read(conditions.Tolerances, objects, token)).Bind(static read => IO.lift(read)),
            (false, DuplicateExtent.Partial) => IO.fail<Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)>>(Fault.Of(RhinoReason.Unavailable, Extent)),
            (false, DuplicateExtent.WholeCurves or DuplicateExtent.Segments) =>
                from answered in IO.lift(() => (
                    Indices: GeometryBase.GetOverlaps(objects, Plane, conditions.Tolerances.Absolute, Extent is DuplicateExtent.WholeCurves, Locked, LockedExclusive,
                        out bool[] entire, out ComponentIndex[][] removed, out Curve[] replacements),
                    Entire: entire, Removed: removed, Replacements: replacements))
                from indices in IO.lift(Conversions.Required(answered.Indices, subject: nameof(GeometryBase.GetOverlaps)))
                from replacements in Products.Transfer(toSeq(indices).Map((_, at) => Products.Maybe(() => answered.Replacements[at])))
                select replacements.Map((replacement, at) => (Object: indices[at], Entire: answered.Entire[at], Removed: toSeq(answered.Removed[at]), Replacement: replacement)).Strict(),
        }));

    private unsafe Fin<Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)>> Read(Tolerances tolerances, Seq<GeometryBase> objects, CancellationToken token) {
        using SimpleArrayGeometryPointer geometries = new(objects);
        using SimpleArrayGeometryPointer locked = new(Locked);
        return Native.Cancelable(cancellation => Native.Rows<rasm_rhino_overlap_fate, (int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)>(
            (Extent, objects.Count), static fate => (
                fate.@object,
                fate.entire,
                toSeq(new ReadOnlySpan<ComponentIndex>(fate.segments, checked((int)fate.segment_count)).ToArray()),
                Optional(Interop.CreateFromNativePointer((nint)fate.replacement) as Curve)),
            fates => {
                rasm_rhino_overlap options = new() {
                    plane = Plane,
                    tolerance = tolerances.Absolute,
                    locked = Locked.IsEmpty ? null : (void*)locked.ConstPointer(),
                    mode = Extent switch {
                        DuplicateExtent.WholeCurves => rasm_rhino_overlap_mode.whole_curves,
                        DuplicateExtent.Segments => rasm_rhino_overlap_mode.segments,
                        DuplicateExtent.Partial => rasm_rhino_overlap_mode.partial,
                    },
                    locked_alone = LockedExclusive,
                    cancellation = cancellation,
                };
                return ModelingNative.rasm_rhino_overlaps_read((void*)geometries.ConstPointer(), &options, *fates);
            }, objects, Locked, geometries, locked), token);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Search {

    // --- [BOXES]

    public static IO<Seq<(int First, int Second)>> Overlaps(Sets<BoundingBox> boxes, double distance)
        => (boxes switch {
            Sets<BoundingBox>.Within within => Planted(within.Items)
                .Bind(tree => Collected(tree.Count > 0, found => tree.SearchOverlaps(distance, found, tag: null), static found => (First: found.Id, Second: found.IdB))),
            Sets<BoundingBox>.Between between => from first in Planted(between.First)
                                                 from second in Planted(between.Second)
                                                 from pairs in Collected(first.Count > 0 && second.Count > 0, found => RTree.SearchOverlaps(first, second, distance, found),
                                                     static found => (First: found.Id, Second: found.IdB))
                                                 select pairs,
        }).Bracket();

    public static IO<Seq<Seq<int>>> Within(Seq<BoundingBox> boxes, Seq<SearchRegion> regions)
        => Planted(boxes).Bind(tree => Products.Each(regions.Map(region => region switch {
            BoundingBox box => Collected(tree.Count > 0, found => tree.Search(box, found), static found => found.Id),
            Sphere sphere => Collected(tree.Count > 0, found => tree.Search(sphere, found), static found => found.Id),
        }))).Bracket();

    // --- [POINTS]

    public static IO<Seq<Seq<int>>> Neighbours(SearchPoints points, Seq<Point3d> queries, Proximity proximity)
        => IO.lift(() => (points, proximity) switch {
                (Seq<Point3d> held, Proximity.Nearest { Count: var count }) => RTree.Point3dKNeighbors(held, queries, count),
                (Seq<Point3d> held, Proximity.Radius { Distance: var distance }) => RTree.Point3dClosestPoints(held, queries, distance),
                (PointCloud cloud, Proximity.Nearest { Count: var count }) => RTree.PointCloudKNeighbors(cloud, queries, count),
                (PointCloud cloud, Proximity.Radius { Distance: var distance }) => RTree.PointCloudClosestPoints(cloud, queries, distance),
            })
            .Bind(static found => IO.lift(() => toSeq(found).Map(static near => toSeq(near)).Strict())
                .Ensuring(IO.lift(() => Optional(found as IDisposable).Iter(static search => search.Dispose()))));

    // --- [PLANTING]

    private static IO<RTree> Planted(Seq<BoundingBox> boxes)
        => from tree in use(static () => new RTree())
           from token in cancelToken
           from planted in IO.lift(() => boxes.Map(static (box, index) => (Box: box, Index: index)).MapM(row => token.IsCancellationRequested
               ? Errors.Cancelled
               : Fault.Unless(tree.Insert(row.Box, row.Index), RhinoReason.Declined, row.Box, row.Index)))
           select tree;

    private static IO<Seq<T>> Collected<T>(bool planted, Func<EventHandler<RTreeEventArgs>, bool> search, Func<RTreeEventArgs, T> row)
        => from token in cancelToken
           from rows in atomIO(Seq<T>())
           from searched in IO.lift(() => search((_, found) => {
               rows.Swap(held => held.Add(row(found)));
               found.Cancel = token.IsCancellationRequested;
           }))
           from settled in IO.lift(token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(searched || !planted, RhinoReason.Declined, rows.Value.Count))
           select rows.Value;

    // --- [TREES]

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Unit> Indexed(Seq<GeometryBase> geometry, CancellationToken token)
        => geometry.Filter(static held => held is Curve or Mesh).MapM(held => Native.Cancelable(cancellation =>
                Native.Value<byte>(held.ObjectType, _ => ModelingNative.rasm_rhino_search_tree_build((void*)Interop.NativeGeometryConstPointer(held), cancellation), held), token))
            .Map(static _ => unit);
}
