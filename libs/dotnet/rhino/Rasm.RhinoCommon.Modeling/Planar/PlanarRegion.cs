using NetTopologySuite;
using NetTopologySuite.Geometries;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Planar;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlanarRegion {
    private PlanarRegion(Curve boundary, Seq<Curve> holes) => (Boundary, Holes) = (boundary, holes);

    public Curve Boundary { get; }

    public Seq<Curve> Holes { get; }

    [MethodShape]
    public static Fin<PlanarRegion> Validated(Curve boundary, Seq<Curve> holes)
        => (Fault.Unless(boundary.IsClosed, RhinoReason.Invalid, boundary.IsClosed), Products.Each(holes, static (hole, index) => Fault.Unless(hole.IsClosed, RhinoReason.Invalid, hole.IsClosed, index)))
            .Apply((_, _) => new PlanarRegion(boundary, holes))
            .As();
}

public sealed record PlanarSubject(Plane Plane) {
    public Seq<Point3d> Points { get; init; }

    public Seq<Curve> Curves { get; init; }

    public Seq<PlanarRegion> Regions { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PlanarCoordinates {

    // --- [ANALYSIS]

    internal static GeometryFactory Factory { get; } = NtsGeometryServices.Instance.CreateGeometryFactory();

    internal static IO<T> Analyzed<TInput, T>(PlanarSubject subject, IO<TInput> read, Func<TInput, Fin<T>> analysis)
        => from valid in IO.lift(() => (
                   Fault.Unless(subject.Plane.IsValid, RhinoReason.Invalid, subject.Plane),
                   Fault.Unless(!(subject.Points.IsEmpty && subject.Curves.IsEmpty && subject.Regions.IsEmpty), RhinoReason.Missing, nameof(PlanarSubject)))
               .Apply(static (_, _) => unit)
               .As())
           from input in read
           from analyzed in IO.lift(analysis(input))
           select analyzed;

    // --- [INPUT]

    internal static IO<GeometryCollection> Collection(Tolerances tolerances, PlanarSubject subject)
        => from points in IO.lift(() => Products.Each(subject.Points, (point, index) => Local(tolerances, subject.Plane, point, index).Map(static at => Factory.CreatePoint(at))))
           from curves in Products.Each(subject.Curves.Map((curve, index) => Vertices(tolerances, subject.Plane, curve, index).Map(static vertices => Factory.CreateLineString([.. vertices]))))
           from regions in Products.Each(subject.Regions.Map((region, index) => Shape(tolerances, subject.Plane, region, index)))
           select Factory.CreateGeometryCollection([.. points, .. curves, .. regions]);

    internal static IO<MultiPolygon> Polygonal(Tolerances tolerances, Plane plane, Seq<PlanarRegion> regions)
        => Products.Each(regions.Map((region, index) => Shape(tolerances, plane, region, index))).Map(static shapes => Factory.CreateMultiPolygon([.. shapes]));

    internal static IO<Polygon> Shape(Tolerances tolerances, Plane plane, PlanarRegion region, int index)
        => from shell in Vertices(tolerances, plane, region.Boundary, index)
           from holes in Products.Each(region.Holes.Map(hole => Vertices(tolerances, plane, hole, index)))
           select Factory.CreatePolygon(Factory.CreateLinearRing([.. shell]), [.. holes.Map(static hole => Factory.CreateLinearRing([.. hole]))]);

    internal static IO<Seq<Coordinate>> Vertices(Tolerances tolerances, Plane plane, Curve curve, int index)
        => (from lines in Products.Acquired(Products.Of(() => curve.ToPolyline(tolerances.Absolute, tolerances.Angle, 0d, 0d)))
            from vertices in IO.lift(Products.Each(toSeq(lines.ToPolyline()), (vertex, _) => Local(tolerances, plane, vertex, index)))
            from ring in IO.lift(curve.IsClosed
                ? Fault.Unless(vertices.Count >= 4, RhinoReason.OutOfRange, vertices.Count, index).Map(_ => vertices.Init.Add(vertices[0].Copy()))
                : vertices)
            select ring).Bracket();

    internal static Fin<Coordinate> Local(Tolerances tolerances, Plane plane, Point3d point, int index)
        => (point - plane.Origin) switch {
            var offset when double.Abs(offset * plane.ZAxis) <= tolerances.Absolute => new Coordinate(offset * plane.XAxis, offset * plane.YAxis),
            var offset => Fault.Of(RhinoReason.OutOfRange, offset * plane.ZAxis, index),
        };

    // --- [OUTPUT]

    internal static Point3d World(Plane plane, Coordinate at) => plane.PointAt(at.X, at.Y);

    internal static Line Segment(Plane plane, LineString segment) => new(World(plane, segment.GetCoordinateN(0)), World(plane, segment.GetCoordinateN(1)));

    internal static Polyline Ring(Plane plane, LineString ring) => [.. ring.Coordinates.Select(at => World(plane, at))];
}
