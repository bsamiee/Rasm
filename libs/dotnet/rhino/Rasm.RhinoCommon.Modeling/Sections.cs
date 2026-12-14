using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SectionSubject {
    public Transform Xform { get; init; } = Transform.Identity;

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
        => (Fault.Unless(values.Count == mesh.Vertices.Count && mesh.TextureCoordinates.Count == mesh.Vertices.Count, RhinoReason.Mismatched, (values.Count, mesh.Vertices.Count, mesh.TextureCoordinates.Count)),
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
            from sections in Products.Each(stations.Map((station, index) => Sectioned(tolerances, source, station.Frame, index, joinCurves, cache, token))).BracketFail()
            select sections).Bracket();

    private static IO<Section> Sectioned(Tolerances tolerances, SectionSubject source, Plane plane, int index, bool joinCurves, PlaneIntersectionCache cache, CancellationToken token)
        => source.Switch<(GeometryBase, bool, bool, RhinoDoc?)>(
            shape: static shape => (shape.Geometry, false, false, null),
            cloud: static cloud => (cloud.Geometry, cloud.PointCloudAsPoints, false, null),
            instance: static instance => (instance.Geometry, false, instance.IncludeHiddenObjects, instance.Document)) switch {
                var (geometry, pointCloudAsPoints, includeHiddenObjects, document) =>
                    from cut in IO.lift(() => (
                        Accepted: Intersection.GeometryPlane(geometry, plane, tolerances.Absolute, joinCurves, pointCloudAsPoints, includeHiddenObjects, document, source.Xform, cache, token, out Curve[] curves, out Point3d[] points),
                        Curves: curves, Points: points))
                    from kept in Products.Acquired(Products.Many(() => cut.Curves, required: false))
                    from accepted in IO.lift(Fault.Unless(cut.Accepted, RhinoReason.Declined, plane, index))
                    select new Section(plane, kept, Conversions.Rows(cut.Points)),
            };

    // --- [LEVELS]

    public static IO<Seq<(double Level, Seq<Curve> Curves)>> Levels(Tolerances tolerances, MeshField field, Seq<double> levels)
        => (from lifted in use(Products.Of(field.Mesh.DuplicateMesh))
            from written in IO.lift(Products.Each(field.Values, (value, vertex) => Fault.Unless(
                lifted.Vertices.SetVertex(vertex, field.Mesh.TextureCoordinates[vertex].X, field.Mesh.TextureCoordinates[vertex].Y, value), RhinoReason.Declined, value, vertex)))
            from normals in IO.lift(lifted.RebuildNormals)
            from cache in use(static () => new MeshIntersectionCache())
            from sections in Products.Each(levels.Map((level, index) => Level(tolerances, field.Mesh, lifted, cache, level, index)))
            select levels.Zip(sections, static (level, curves) => (Level: level, Curves: curves)).Strict()).Bracket();

    private static IO<Seq<Curve>> Level(Tolerances tolerances, Mesh source, Mesh lifted, MeshIntersectionCache cache, double level, int index)
        => (from loops in IO.lift(() => Products.Each(
            Conversions.Rows(Intersection.MeshPlane(lifted, cache, [new Plane(new Point3d(0d, 0d, level), Vector3d.ZAxis)], tolerances.MeshIntersection)),
            (loop, _) => Mapped(tolerances, source, lifted, loop, index)))
            from pieces in Products.Acquired(Products.Many(() => loops.Map(static loop => loop.ToPolylineCurve()), required: false))
            from curves in Products.Many(() => Curve.JoinCurves(pieces, tolerances.Absolute), required: false)
            select curves).Bracket();

    private static Fin<Polyline> Mapped(Tolerances tolerances, Mesh source, Mesh lifted, Polyline loop, int index)
        => Products.Each(toSeq(loop), (point, _) =>
                Conversions.Required(lifted.ClosestMeshPoint(point, tolerances.MeshIntersection), index)
                    .Bind(found => Conversions.Required(Conversions.Present(source.PointAt(found)), index)))
            .Map(static points => new Polyline(points));
}
