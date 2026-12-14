using NetTopologySuite;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Algorithm.Construct;
using NetTopologySuite.Algorithm.Hull;
using NetTopologySuite.Geometries;
using NetTopologySuite.Triangulate;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlanarRegion {
    private PlanarRegion(Curve boundary, Seq<Curve> holes) => (Boundary, Holes) = (boundary, holes);

    public Curve Boundary { get; }

    public Seq<Curve> Holes { get; }

    public static Fin<PlanarRegion> Validated(Curve boundary, Seq<Curve> holes)
        => (Fault.Unless(boundary.IsClosed, RhinoReason.Invalid, boundary.IsClosed), Products.Each(holes, static (hole, index) => Fault.Unless(hole.IsClosed, RhinoReason.Invalid, hole.IsClosed, index)))
            .Apply((_, _) => new PlanarRegion(boundary, holes)).As();
}

public sealed record PlanarGeometry {
    private PlanarGeometry(Seq<Point3d> points, Seq<Curve> curves, Seq<PlanarRegion> regions) => (Points, Curves, Regions) = (points, curves, regions);

    public Seq<Point3d> Points { get; }

    public Seq<Curve> Curves { get; }

    public Seq<PlanarRegion> Regions { get; }

    public static Fin<PlanarGeometry> Validated(Seq<Point3d> points, Seq<Curve> curves, Seq<PlanarRegion> regions)
        => Fault.Unless(!(points.IsEmpty && curves.IsEmpty && regions.IsEmpty), RhinoReason.Missing, nameof(PlanarGeometry)).Map(_ => new PlanarGeometry(points, curves, regions));
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ConcaveCriterion {
    public sealed record MaximumEdgeLength(double Length) : ConcaveCriterion;

    public sealed record MaximumEdgeLengthRatio(double Ratio) : ConcaveCriterion;

    public sealed record Alpha(double Radius) : ConcaveCriterion;

    internal Fin<Func<MultiPoint, bool, NetTopologySuite.Geometries.Geometry>> Hull
        => Switch(
            maximumEdgeLength: static of => Fault.Unless(of.Length is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, of)
                .Map(_ => fun((MultiPoint points, bool holes) => ConcaveHull.ConcaveHullByLength(points, of.Length, holes))),
            maximumEdgeLengthRatio: static of => Fault.Unless(of.Ratio is >= 0d and <= 1d, RhinoReason.OutOfRange, of)
                .Map(_ => fun((MultiPoint points, bool holes) => ConcaveHull.ConcaveHullByLengthRatio(points, of.Ratio, holes))),
            alpha: static of => Fault.Unless(of.Radius is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, of)
                .Map(_ => fun((MultiPoint points, bool holes) => ConcaveHull.AlphaShape(points, of.Radius, holes))));
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record PlanarEnclosure {
    public sealed record Rectangle(Rectangle3d Bounds) : PlanarEnclosure;

    public sealed record Segment(Line Line) : PlanarEnclosure;

    public sealed record Single(Point3d Location) : PlanarEnclosure;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Planar {

    // --- [CIRCLES]

    public static IO<(Circle Circle, Point3d RadiusPoint)> InscribedCircle(Tolerances tolerances, Plane plane, IterableNE<PlanarRegion> regions)
        => Analyzed(plane, () => Polygonal(tolerances, plane, toSeq(regions)), polygonal => Radius(plane, MaximumInscribedCircle.GetRadiusLine(polygonal, tolerances.Absolute)));

    public static IO<(Circle Circle, Point3d RadiusPoint)> EmptyCircle(Tolerances tolerances, Plane plane, PlanarGeometry obstacles, Seq<PlanarRegion> boundary)
        => Analyzed(
            plane,
            () =>
                from held in Collection(tolerances, plane, obstacles)
                from within in Polygonal(tolerances, plane, boundary)
                select (Obstacles: held, Boundary: within),
            input => Radius(plane, LargestEmptyCircle.GetRadiusLine(input.Obstacles, input.Boundary, tolerances.Absolute)));

    // --- [ENCLOSURES]

    public static IO<PlanarEnclosure> EnclosingRectangle(Tolerances tolerances, Plane plane, PlanarGeometry input)
        => Analyzed(plane, () => Collection(tolerances, plane, input), geometry => Enclosure(plane, MinimumAreaRectangle.GetMinimumRectangle(geometry)));

    public static IO<(Line Diameter, Line SupportingSegment, PlanarEnclosure Rectangle)> Width(Tolerances tolerances, Plane plane, PlanarGeometry input)
        => Analyzed(plane, () => Collection(tolerances, plane, input), geometry => {
            MinimumDiameter diameter = new(geometry);
            return Enclosure(plane, diameter.GetMinimumRectangle())
                .Map(rectangle => (Diameter: Segment(plane, diameter.Diameter), SupportingSegment: Segment(plane, diameter.SupportingSegment), Rectangle: rectangle));
        });

    // --- [HULLS]

    public static IO<(Polyline Boundary, Seq<Polyline> Holes)> ConcaveBoundary(Tolerances tolerances, Plane plane, Seq<Point3d> points, ConcaveCriterion criterion, bool holesAllowed)
        => Analyzed(
            plane,
            () =>
                from hull in IO.lift(criterion.Hull)
                from coordinates in IO.lift(Products.Each(points, (point, index) => Local(tolerances, plane, point, index)))
                select (Hull: hull, Points: s_factory.CreateMultiPointFromCoords([.. coordinates])),
            input => Region(plane, input.Hull(input.Points, holesAllowed)));

    // --- [DIAGRAMS]

    public static IO<Seq<(Point3d Site, Polyline Cell)>> Voronoi(Tolerances tolerances, Rectangle3d frame, Seq<Point3d> sites)
        => from envelope in IO.lift(() => Fault.Unless(frame.IsValid && frame.Width > 0 && frame.Height > 0, RhinoReason.Invalid, frame).Map(_ => new Envelope(frame.X.Min, frame.X.Max, frame.Y.Min, frame.Y.Max)))
           from coordinates in IO.lift(Products.Each(sites, (site, index) =>
               from at in Local(tolerances, frame.Plane, site, index)
               from covered in Fault.Unless(envelope.Covers(at), RhinoReason.OutOfRange, site, index)
               select at))
           from diagram in IO.lift(() => {
               VoronoiDiagramBuilder builder = new() { ClipEnvelope = envelope, Tolerance = tolerances.Absolute };
               builder.SetSites([.. coordinates]);
               return builder.GetDiagram(s_factory);
           })
           from cells in IO.lift(Products.Each(toSeq(diagram.Geometries), (cell, index) => cell switch {
               Polygon { UserData: Coordinate site } polygon => Fin.Succ((Site: World(frame.Plane, site), Cell: Ring(frame.Plane, polygon.Shell))),
               _ => Fault.Of(RhinoReason.Mismatched, cell.GeometryType, index),
           }))
           select cells;

    // --- [BOUNDARY]

    private static readonly GeometryFactory s_factory = NtsGeometryServices.Instance.CreateGeometryFactory();

    private static IO<T> Analyzed<TInput, T>(Plane plane, Func<IO<TInput>> read, Func<TInput, Fin<T>> analysis)
        => IO.lift(() => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane))
            .Bind(_ => read().Bind(input => IO.lift(analysis(input))));

    private static IO<GeometryCollection> Collection(Tolerances tolerances, Plane plane, PlanarGeometry geometry)
        => from points in IO.lift(() => Products.Each(geometry.Points, (point, index) => Local(tolerances, plane, point, index).Map(static at => s_factory.CreatePoint(at))))
           from curves in Products.Each(geometry.Curves.Map((curve, index) => Vertices(tolerances, plane, curve, index).Map(static vertices => s_factory.CreateLineString([.. vertices]))))
           from regions in Products.Each(geometry.Regions.Map((region, index) => Shape(tolerances, plane, region, index)))
           select s_factory.CreateGeometryCollection([.. points, .. curves, .. regions]);

    private static IO<MultiPolygon> Polygonal(Tolerances tolerances, Plane plane, Seq<PlanarRegion> regions)
        => Products.Each(regions.Map((region, index) => Shape(tolerances, plane, region, index))).Map(static shapes => s_factory.CreateMultiPolygon([.. shapes]));

    private static IO<Polygon> Shape(Tolerances tolerances, Plane plane, PlanarRegion region, int index)
        => from shell in Vertices(tolerances, plane, region.Boundary, index)
           from holes in Products.Each(region.Holes.Map(hole => Vertices(tolerances, plane, hole, index)))
           select s_factory.CreatePolygon(s_factory.CreateLinearRing([.. shell]), [.. holes.Map(static hole => s_factory.CreateLinearRing([.. hole]))]);

    private static IO<Seq<Coordinate>> Vertices(Tolerances tolerances, Plane plane, Curve curve, int index)
        => (from lines in Products.Acquired(Products.Of(() => curve.ToPolyline(tolerances.Absolute, tolerances.Angle, 0, 0)))
            from vertices in IO.lift(Products.Each(toSeq(lines.ToPolyline()), (vertex, _) => Local(tolerances, plane, vertex, index)))
            from ring in IO.lift(curve.IsClosed
                ? Fault.Unless(vertices.Count >= 4, RhinoReason.OutOfRange, vertices.Count, index).Map(_ => vertices.Init.Add(vertices[0].Copy()))
                : vertices)
            select ring).Bracket();

    private static Fin<Coordinate> Local(Tolerances tolerances, Plane plane, Point3d point, int index) {
        Vector3d offset = point - plane.Origin;
        double height = offset * plane.ZAxis;
        return Fault.Unless(Math.Abs(height) <= tolerances.Absolute, RhinoReason.OutOfRange, height, index).Map(_ => new Coordinate(offset * plane.XAxis, offset * plane.YAxis));
    }

    private static Point3d World(Plane plane, Coordinate at) => plane.PointAt(at.X, at.Y);

    private static Line Segment(Plane plane, LineString segment) => new(World(plane, segment.GetCoordinateN(0)), World(plane, segment.GetCoordinateN(1)));

    private static Polyline Ring(Plane plane, LineString ring) => [.. ring.Coordinates.Select(at => World(plane, at))];

    private static Fin<(Circle Circle, Point3d RadiusPoint)> Radius(Plane plane, LineString radius) {
        Line line = Segment(plane, radius);
        return (Circle: new Circle(new Plane(line.From, plane.XAxis, plane.YAxis), line.Length), RadiusPoint: line.To);
    }

    private static Fin<(Polyline Boundary, Seq<Polyline> Holes)> Region(Plane plane, NetTopologySuite.Geometries.Geometry hull)
        => hull switch {
            Polygon { IsEmpty: false } polygon => (Boundary: Ring(plane, polygon.Shell), Holes: toSeq(polygon.Holes).Map(hole => Ring(plane, hole)).Strict()),
            _ => Fault.Of(hull.IsEmpty ? RhinoReason.Missing : RhinoReason.Mismatched, hull.GeometryType),
        };

    private static Fin<PlanarEnclosure> Enclosure(Plane plane, NetTopologySuite.Geometries.Geometry enclosure)
        => enclosure switch {
            Polygon { IsEmpty: false } rectangle => Framed(plane, rectangle.Shell.GetCoordinateN(0), rectangle.Shell.GetCoordinateN(1), rectangle.Shell.GetCoordinateN(3)),
            LineString { NumPoints: 2 } segment => new PlanarEnclosure.Segment(Segment(plane, segment)),
            NetTopologySuite.Geometries.Point { IsEmpty: false } point => new PlanarEnclosure.Single(World(plane, point.Coordinate)),
            _ => Fault.Of(enclosure.IsEmpty ? RhinoReason.Missing : RhinoReason.Mismatched, enclosure.GeometryType),
        };

    private static PlanarEnclosure.Rectangle Framed(Plane plane, Coordinate corner, Coordinate along, Coordinate across) {
        (double x, double y) = (along.X - corner.X, along.Y - corner.Y);
        double width = along.Distance(corner);
        double height = ((x * (across.Y - corner.Y)) - (y * (across.X - corner.X))) / width;
        Plane frame = new(World(plane, corner), (x * plane.XAxis) + (y * plane.YAxis), (x * plane.YAxis) - (y * plane.XAxis));
        return new PlanarEnclosure.Rectangle(new Rectangle3d(frame, new Interval(0d, width), new Interval(double.Min(0d, height), double.Max(0d, height))));
    }
}
