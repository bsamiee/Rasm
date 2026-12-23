using NetTopologySuite.Geometries;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Planar;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlanarRegion {
    public Curve Boundary { get; }

    public Seq<Curve> Holes { get; }

    private PlanarRegion(Curve boundary, Seq<Curve> holes) => (Boundary, Holes) = (boundary, holes);

    [MethodShape]
    public static Fin<PlanarRegion> Validated(Curve boundary, Seq<Curve> holes)
        => (Fault.Unless(boundary.IsClosed, RhinoReason.Invalid, nameof(Boundary)), Calls.Each(holes, static (hole, index) => Fault.Unless(hole.IsClosed, RhinoReason.Invalid, nameof(Holes), index)))
            .Apply((_, _) => new PlanarRegion(boundary, holes))
            .As();
}

public sealed record PlanarSubject(Plane Plane) {
    public Seq<Point3d> Points { get; init; }

    public Seq<Curve> Curves { get; init; }

    public Seq<PlanarRegion> Regions { get; init; }

    internal IO<GeometryCollection> Collection(Tolerances tolerances)
        => from points in Sites(tolerances)
           from curves in Calls.Each(Curves.Map((curve, index) => Vertices(tolerances, curve, index)
               .Map(static vertices => GeometryFactory.Default.CreateLineString([.. vertices]))))
           from regions in Polygons(tolerances)
           from present in IO.lift(Fault.Unless(!(points.IsEmpty && curves.IsEmpty && regions.IsEmpty), RhinoReason.Missing, nameof(PlanarSubject)))
           select GeometryFactory.Default.CreateGeometryCollection([.. points.Map(static at => GeometryFactory.Default.CreatePoint(at)), .. curves, .. regions]);

    internal IO<Seq<Coordinate>> Sites(Tolerances tolerances)
        => IO.lift(() => Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane)
            .Bind(_ => Calls.Each(Points, (point, index) => Local(tolerances, point, index))));

    internal IO<MultiPolygon> Polygonal(Tolerances tolerances)
        => from plane in IO.lift(() => Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane))
           from present in IO.lift(Fault.Unless(!Regions.IsEmpty, RhinoReason.Missing, nameof(Regions)))
           from polygons in Polygons(tolerances)
           let shape = GeometryFactory.Default.CreateMultiPolygon([.. polygons])
           from valid in IO.lift(Fault.Unless(shape.IsValid, RhinoReason.Invalid, nameof(Regions)))
           select shape;

    private IO<Seq<Polygon>> Polygons(Tolerances tolerances) {
        IO<LinearRing> Boundary(Curve curve, int index)
            => Vertices(tolerances, curve, index, ring: true).Map(static vertices => GeometryFactory.Default.CreateLinearRing([.. vertices]));

        return Calls.Each(Regions.Map((region, index) =>
            from shell in Boundary(region.Boundary, index)
            from holes in Calls.Each(region.Holes.Map(hole => Boundary(hole, index)))
            let polygon = GeometryFactory.Default.CreatePolygon(shell, [.. holes])
            from valid in IO.lift(Fault.Unless(polygon.IsValid, RhinoReason.Invalid, region, index))
            select polygon));
    }

    private IO<Seq<Coordinate>> Vertices(Tolerances tolerances, Curve curve, int index, bool ring = false)
        => Calls.OnGeometry([curve],
            (from points in IO.lift(() => curve.TryGetPolyline(out Polyline polyline) ? Some(polyline) : Option<Polyline>.None)
             from polyline in points.Match(Some: static line => IO.pure(line), None: () =>
                 Scopes.Acquired(Calls.Of(() => curve.ToPolyline(tolerances.Absolute, tolerances.Angle, 0d, 0d))).Map(static lines => lines.ToPolyline()))
             from vertices in IO.lift(Calls.Each(toSeq(polyline), (vertex, _) => Local(tolerances, vertex, index)))
             let closed = curve.IsClosed
             from boundary in IO.lift(Fault.Unless(!ring || closed, RhinoReason.Invalid, curve.ObjectType, index))
             from enough in IO.lift(Fault.Unless(vertices.Count >= (closed ? 4 : 2), RhinoReason.OutOfRange, vertices.Count, index))
             select closed ? vertices.Init.Add(vertices[0].Copy()) : vertices).Bracket());

    private Fin<Coordinate> Local(Tolerances tolerances, Point3d point, int index)
        => !point.IsValid || !Plane.RemapToPlaneSpace(point, out Point3d local) ? Fault.Of(RhinoReason.Invalid, point, index)
            : double.Abs(local.Z) <= tolerances.Absolute ? new Coordinate(local.X, local.Y) : Fault.Of(RhinoReason.OutOfRange, local.Z, index);

    internal Point3d World(Coordinate at) => Plane.PointAt(at.X, at.Y);

    internal Line Segment(LineString line) => new(World(line.GetCoordinateN(0)), World(line.GetCoordinateN(1)));

    internal Polyline Ring(LineString ring) => [.. ring.Coordinates.Select(World)];
}
