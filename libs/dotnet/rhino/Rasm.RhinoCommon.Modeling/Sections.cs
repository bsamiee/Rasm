using System.Collections.Generic;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.Geometry.Intersect;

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
            .Apply((_, _) => new MeshField(mesh, values.Strict())).As();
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

    public static IO<Seq<(double Level, Seq<Curve> Curves)>> Levels(MeshField field, Seq<double> levels)
        => from finite in IO.lift(() => Products.Each(levels, static (level, index) => Fault.Unless(double.IsFinite(level), RhinoReason.OutOfRange, level, index)))
           from triangles in IO.lift(() => Triangles(field))
           from curves in Products.Transfer(levels.Map(level => Products.Many<Curve>(() => Chained(Crossings(triangles, level)).Map(static points => new PolylineCurve(points)), required: false)))
           select levels.Zip(curves, static (level, chains) => (Level: level, Curves: chains)).Strict();

    private static ImmutableArray<(Station A, Station B, Station C, double Least, double Most)> Triangles(MeshField field) {
        ImmutableArray<Station> stations = [.. field.Mesh.Vertices.ToPoint3dArray().Zip(field.Values, static (at, value) => new Station(at, value))];
        return [
            .. field.Mesh.Faces
                .SelectMany(static face => face.IsQuad ? Seq((face.A, face.B, face.C), (face.A, B: face.C, C: face.D)) : Seq((face.A, face.B, face.C)))
                .Select(corner => (A: stations[corner.A], B: stations[corner.B], C: stations[corner.C]))
                .Select(static corner => (
                    corner.A, corner.B, corner.C,
                    Least: double.Min(corner.A.Value, double.Min(corner.B.Value, corner.C.Value)),
                    Most: double.Max(corner.A.Value, double.Max(corner.B.Value, corner.C.Value)))),
        ];
    }

    private static Seq<(Point3d From, Point3d To)> Crossings(ImmutableArray<(Station A, Station B, Station C, double Least, double Most)> triangles, double level)
        => toSeq(triangles
            .Where(triangle => triangle.Least < level && triangle.Most >= level)
            .Select(triangle => Seq((From: triangle.A, To: triangle.B), (From: triangle.B, To: triangle.C), (From: triangle.C, To: triangle.A))
                .Filter(side => (side.From.Value < level) != (side.To.Value < level))
                .Map(side => side.From.Value < side.To.Value ? Station.Crossing(side.From, side.To, level) : Station.Crossing(side.To, side.From, level)))
            .Select(static ends => ends[0] < ends[1] ? (From: ends[0], To: ends[1]) : (From: ends[1], To: ends[0]))
            .Where(static segment => segment.From != segment.To)
            .Distinct()).Strict();

    private static Seq<Seq<Point3d>> Chained(Seq<(Point3d From, Point3d To)> segments) {
        ImmutableArray<Point3d> ends = [.. segments.Bind(static segment => Seq(segment.From, segment.To))];
        FrozenDictionary<int, int> onward = Enumerable.Range(0, ends.Length).GroupBy(end => ends[end])
            .Select(static meeting => toSeq(meeting).Strict()).Where(static meeting => meeting.Count is 2)
            .SelectMany(static meeting => Seq(KeyValuePair.Create(meeting[0], meeting[1]), KeyValuePair.Create(meeting[1], meeting[0]))).ToFrozenDictionary();
        return toSeq(Enumerable.Range(0, ends.Length).OrderBy(onward.ContainsKey))
            .Fold((Walked: HashSet<int>(), Trails: Seq<Seq<int>>()), (held, start) => held.Walked.Contains(start / 2) ? held : Walked(held, Trail(onward, start))).Trails
            .Map(trail => trail.Add(trail[^1] ^ 1).Map(end => ends[end]).Strict()).Strict();
    }

    private static (LanguageExt.HashSet<int> Walked, Seq<Seq<int>> Trails) Walked((LanguageExt.HashSet<int> Walked, Seq<Seq<int>> Trails) held, Seq<int> trail)
        => (held.Walked.TryAddRange(trail.Map(static end => end / 2)), held.Trails.Add(trail));

    private static Seq<int> Trail(FrozenDictionary<int, int> onward, int start)
        => toSeq(LanguageExt.List.unfold(Some(start), held => held.Map(end => (end, onward.TryGetValue(end ^ 1, out int next) && next != start ? Some(next) : None)))).Strict();

    private readonly record struct Station(Point3d At, double Value) {
        public static Point3d Crossing(Station below, Station above, double level) {
            double share = (level - below.Value) / (above.Value - below.Value);
            return new(double.Lerp(below.At.X, above.At.X, share), double.Lerp(below.At.Y, above.At.Y, share), double.Lerp(below.At.Z, above.At.Z, share));
        }
    }
}
