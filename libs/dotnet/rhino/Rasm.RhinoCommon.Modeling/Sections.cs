using System.Collections.Generic;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.Geometry.Intersect;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SectionSubject {
    public Transform Xform { get; init; } = Transform.Identity;

    internal (GeometryBase Geometry, bool PointCloudAsPoints, bool IncludeHiddenObjects, RhinoDoc? Document) Operand => Switch<(GeometryBase, bool, bool, RhinoDoc?)>(
        shape: static shape => (shape.Geometry, false, false, null),
        cloud: static cloud => (cloud.Geometry, cloud.PointCloudAsPoints, false, null),
        instance: static instance => (instance.Geometry, false, instance.IncludeHiddenObjects, instance.Document));

    public sealed record Shape : SectionSubject {
        private Shape(GeometryBase geometry) => Geometry = geometry;

        public GeometryBase Geometry { get; }

        public static Fin<SectionSubject> Of(GeometryBase geometry)
            => geometry is InstanceReferenceGeometry or PointCloud
                ? Fault.Of(RhinoReason.Mismatched, geometry.ObjectType)
                : new Shape(geometry);
    }

    public sealed record Cloud(PointCloud Geometry, bool PointCloudAsPoints) : SectionSubject;

    public sealed record Instance(InstanceReferenceGeometry Geometry, RhinoDoc Document, bool IncludeHiddenObjects) : SectionSubject;
}

public sealed record Section(Plane Plane, Seq<Curve> Curves, Seq<Point3d> Points);

public sealed record MeshField {
    private MeshField(Mesh mesh, Seq<double> values) => (Mesh, Values) = (mesh, values);

    public Mesh Mesh { get; }

    public Seq<double> Values { get; }

    public static Fin<MeshField> Validated(Mesh mesh, Seq<double> values)
        => (Fault.Unless(values.Count == mesh.Vertices.Count, RhinoReason.Mismatched, (values.Count, mesh.Vertices.Count)),
         Products.Each(values, static (value, index) => Fault.Unless(double.IsFinite(value), RhinoReason.OutOfRange, value, index)))
            .Apply((_, _) => new MeshField(mesh, values)).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Sections {

    // --- [CUTS]

    public static IO<Seq<Section>> Cut(Tolerances tolerances, SectionSubject source, Frames frames, bool joinCurves)
        => (from stations in IO.lift(frames.Stations(tolerances))
            from cache in use(static () => new PlaneIntersectionCache())
            from token in cancelToken
            let operand = source.Operand
            from sections in Products.Each(stations.Map((station, index) =>
                from cut in IO.lift(() => (
                    Accepted: Intersection.GeometryPlane(operand.Geometry, station.Frame, tolerances.Absolute, joinCurves, operand.PointCloudAsPoints, operand.IncludeHiddenObjects, operand.Document, source.Xform, cache, token,
                        out Curve[] curves, out Point3d[] points),
                    Curves: curves, Points: points))
                from kept in Products.Acquired(Products.Many(() => cut.Curves, required: false))
                from accepted in IO.lift(Fault.Unless(cut.Accepted, RhinoReason.Declined, station.Frame, index))
                select new Section(station.Frame, kept, Conversions.Rows(cut.Points)))).BracketFail()
            select sections).Bracket();

    // --- [LEVELS]

    public static IO<Seq<(double Level, Seq<Curve> Curves)>> Levels(Tolerances tolerances, MeshField field, Seq<double> levels)
        => from contours in IO.lift(env => Contours(field, levels, env.Token))
           from curves in Products.Each(contours.Map(lines =>
               (from pieces in Products.Acquired(Products.Many(() => lines.Select(static line => line.ToPolylineCurve()), required: false))
                from joined in Products.Many(() => Curve.JoinCurves(pieces, tolerances.Absolute), required: false)
                select joined).Bracket()))
           select levels.Zip(curves, static (level, joined) => (Level: level, Curves: joined)).Strict();

    private static Seq<Polyline[]> Contours(MeshField field, Seq<double> levels, CancellationToken token) {
        (Point3d[] points, int[] corners, double[] values) = (field.Mesh.Vertices.ToPoint3dArray(), field.Mesh.Faces.ToIntArray(asTriangles: true), [.. field.Values]);
        return toSeq(levels.AsParallel().AsOrdered().WithCancellation(token).Select(level => {
            ((int Above, int Below) Entry, (int Above, int Below) Exit)[] crossings = [.. Enumerable.Range(0, corners.Length / 3)
                .Select(face => Crossing(corners[3 * face], corners[(3 * face) + 1], corners[(3 * face) + 2], values, level)).Where(static crossing => crossing.HasValue).Select(static crossing => crossing.GetValueOrDefault())];
            return Chains(crossings).Select(chain => new Polyline(chain.Select(edge => Placed(edge, points, values, level)).DistinctUntilChanged()))
                .Where(static line => line.Count > 1).ToArray();
        }).ToArray());
    }

    // Names the edges where the level enters and leaves a triangle, each by the vertex on either side.
    private static ((int Above, int Below) Entry, (int Above, int Below) Exit)? Crossing(int a, int b, int c, ReadOnlySpan<double> values, double level)
        => (values[a] >= level, values[b] >= level, values[c] >= level) switch {
            (true, false, false) => ((a, c), (a, b)),
            (false, true, false) => ((b, a), (b, c)),
            (false, false, true) => ((c, b), (c, a)),
            (true, true, false) => ((a, c), (b, c)),
            (false, true, true) => ((b, a), (c, a)),
            (true, false, true) => ((c, b), (a, b)),
            (true, true, true) or (false, false, false) => null,
        };

    // Links each crossing to the one entered where it leaves, then walks open chains from their heads and closed ones from any crossing left.
    private static IEnumerable<IEnumerable<(int Above, int Below)>> Chains(((int Above, int Below) Entry, (int Above, int Below) Exit)[] crossings) {
        Dictionary<(int, int), int> entered = crossings.Index().DistinctBy(static row => row.Item.Entry).ToDictionary(static row => row.Item.Entry, static row => row.Index);
        Dictionary<int, int> next = crossings.Index().Where(row => entered.ContainsKey(row.Item.Exit)).DistinctBy(static row => row.Item.Exit).ToDictionary(static row => row.Index, row => entered[row.Item.Exit]);
        System.Collections.Generic.HashSet<int> seen = [];
        return Enumerable.Range(0, crossings.Length).Except(next.Values).Concat(Enumerable.Range(0, crossings.Length))
            .Select(start => SuperEnumerable.Generate(start, at => next.GetValueOrDefault(at, -1)).TakeWhile(at => at >= 0 && seen.Add(at)).ToArray())
            .Where(static chain => chain.Length > 0)
            .Select(chain => chain.Select(at => crossings[at].Exit).Prepend(crossings[chain[0]].Entry));
    }

    private static Point3d Placed((int Above, int Below) edge, ReadOnlySpan<Point3d> points, ReadOnlySpan<double> values, double level)
        => points[edge.Above] + ((level - values[edge.Above]) / (values[edge.Below] - values[edge.Above]) * (points[edge.Below] - points[edge.Above]));
}
