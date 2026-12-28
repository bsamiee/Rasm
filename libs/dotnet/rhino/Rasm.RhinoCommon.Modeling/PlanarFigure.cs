using NetTopologySuite.Algorithm;
using NetTopologySuite.Algorithm.Construct;
using NetTopologySuite.Algorithm.Hull;
using NetTopologySuite.Geometries;
using NetTopologySuite.Triangulate;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling;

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

public readonly union PlanarEnclosure(Rectangle3d, Line, Point3d, Triangle3d);

public sealed record PlanarFigure(Plane Plane) {
    public Seq<Point3d> Points { get; init; }

    public Seq<Curve> Curves { get; init; }

    public Seq<PlanarRegion> Regions { get; init; }

    // --- [ENCLOSURES]

    public IO<PlanarEnclosure> EnclosingRectangle(Tolerances tolerances)
        => Collection(tolerances).Bind(geometry => IO.lift(Enclosure(MinimumAreaRectangle.GetMinimumRectangle(geometry))));

    public IO<(Line Diameter, Line Support, PlanarEnclosure Rectangle)> LeastWidth(Tolerances tolerances)
        => from geometry in Collection(tolerances)
           let diameter = new MinimumDiameter(geometry)
           from rectangle in IO.lift(Enclosure(diameter.GetMinimumRectangle()))
           select (Segment(diameter.Diameter), Segment(diameter.SupportingSegment), rectangle);

    public IO<PlanarEnclosure> EnclosingTriangle(Tolerances tolerances)
        => Collection(tolerances).Bind(collection => IO.lift(collection.ConvexHull() switch {
            Polygon { IsEmpty: false } hull => Triangle3d.TrySmallestEnclosingTriangle(hull.Shell.Coordinates.Select(static at => new Point2d(at.X, at.Y)), tolerances.Absolute, out Triangle3d flat)
                ? Fin.Succ<PlanarEnclosure>(new Triangle3d(Plane.PointAt(flat.A.X, flat.A.Y), Plane.PointAt(flat.B.X, flat.B.Y), Plane.PointAt(flat.C.X, flat.C.Y)))
                : Fault.Of(RhinoReason.Declined, collection.NumPoints),
            var degenerate => Enclosure(degenerate),
        }));

    private Fin<PlanarEnclosure> Enclosure(NetTopologySuite.Geometries.Geometry enclosure)
        => enclosure switch {
            Polygon { IsEmpty: false } polygon => Rectangle3d.CreateFromPolyline(Ring(polygon.Shell)) switch {
                { IsValid: true } rectangle => Fin.Succ<PlanarEnclosure>(rectangle),
                _ => Fault.Of(RhinoReason.Declined, polygon.GeometryType),
            },
            LineString { NumPoints: 2 } segment => Fin.Succ<PlanarEnclosure>(Segment(segment)),
            NetTopologySuite.Geometries.Point { IsEmpty: false } point => Fin.Succ<PlanarEnclosure>(World(point.Coordinate)),
            _ => Fault.Of(enclosure.IsEmpty ? RhinoReason.Missing : RhinoReason.Mismatched, enclosure.GeometryType),
        };

    // --- [CIRCLES]

    public IO<(Circle Circle, Seq<Point3d> Touching)> InscribedCircle(Tolerances tolerances)
        => Polygonal(tolerances).Bind(region => IO.lift(Struck(MaximumInscribedCircle.GetRadiusLine(region, tolerances.Absolute))));

    public IO<(Circle Circle, Seq<Point3d> Touching)> EmptyCircle(Tolerances tolerances, Seq<PlanarRegion> within = default)
        => from obstacles in Collection(tolerances)
           from radius in within.IsEmpty
               ? IO.lift(() => LargestEmptyCircle.GetRadiusLine(obstacles, tolerances.Absolute))
               : new PlanarFigure(Plane) { Regions = within }.Polygonal(tolerances).Map(boundary => LargestEmptyCircle.GetRadiusLine(obstacles, boundary, tolerances.Absolute))
           from circle in IO.lift(Struck(radius))
           select circle;

    public IO<(Circle Circle, Seq<Point3d> Touching)> EnclosingCircle(Tolerances tolerances)
        => from geometry in Collection(tolerances)
           let coordinates = geometry.Coordinates
           from result in Calls.Accepted(() => (Circle.TrySmallestEnclosingCircle(coordinates.Select(static at => new Point2d(at.X, at.Y)),
               tolerances.Absolute, out Circle flat, out int[] indices), (Flat: flat, Indices: indices)))
           select (new Circle(Plane with { Origin = Plane.PointAt(result.Flat.Center.X, result.Flat.Center.Y) }, result.Flat.Radius),
               toSeq(result.Indices).Map(index => World(coordinates[index])).Strict());

    private Fin<(Circle Circle, Seq<Point3d> Touching)> Struck(LineString radius)
        => Fault.Unless(radius is { NumPoints: 2, Length: > 0d }, RhinoReason.Declined, radius.Length)
            .Map(_ => (new Circle(Plane with { Origin = World(radius.GetCoordinateN(0)) }, radius.Length), Seq(World(radius.GetCoordinateN(1)))));

    // --- [COORDINATES]

    internal IO<GeometryCollection> Collection(Tolerances tolerances)
        => from points in Sites(tolerances)
           from curves in Calls.Each(Curves.Map((curve, index) => Vertices(tolerances, curve, index)
               .Map(static vertices => GeometryFactory.Default.CreateLineString([.. vertices]))))
           from regions in Polygons(tolerances)
           from present in IO.lift(Fault.Unless(!(points.IsEmpty && curves.IsEmpty && regions.IsEmpty), RhinoReason.Missing, nameof(PlanarFigure)))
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

[SmartEnum]
public sealed partial class ConcaveCriterion {
    public static readonly ConcaveCriterion EdgeLength = new(double.MaxValue, ConcaveHull.ConcaveHullByLength);
    public static readonly ConcaveCriterion EdgeLengthRatio = new(1d, ConcaveHull.ConcaveHullByLengthRatio);
    public static readonly ConcaveCriterion AlphaRadius = new(double.MaxValue, ConcaveHull.AlphaShape);

    private readonly double _largest;

    [UseDelegateFromConstructor]
    private partial NetTopologySuite.Geometries.Geometry Fitted(NetTopologySuite.Geometries.Geometry points, double limit, bool holes);

    internal Fin<NetTopologySuite.Geometries.Geometry> Hull(MultiPoint points, double limit, bool holes)
        => Fault.Unless(limit >= 0d && limit <= _largest, RhinoReason.OutOfRange, limit).Map(_ => Fitted(points, limit, holes));
}

public closed record PlanarBoundary : IOperation<PlanarFigure, Shapes<Curve>> {
    public static PlanarBoundary Convex { get; } = new Plain();

    private sealed record Plain : PlanarBoundary { public override string ToString() => nameof(Convex); }

    public sealed record Concave(ConcaveCriterion Criterion, double Limit) : PlanarBoundary {
        public bool Holes { get; init; }
    }

    public sealed record Cells(Interval Width, Interval Height) : PlanarBoundary;

    public IO<Shapes<Curve>> Run(Conditions conditions, PlanarFigure subject)
        => this switch {
            Plain =>
                (from geometry in subject.Collection(conditions.Tolerances)
                 from result in Scopes.Captured(() => (Hull: PolylineCurve.CreateConvexHull2d(
                     [.. geometry.Coordinates.Select(static at => new Point2d(at.X, at.Y))], out int[] vertices), Vertices: vertices), static result => [result.Hull])
                 from hull in Calls.Of(() => result.Hull)
                 from placed in Calls.Accepted(() => hull.Transform(Transform.PlaneToPlane(Plane.WorldXY, subject.Plane)))
                 select new Shapes<Curve>(hull) { Sources = [toSeq(result.Vertices)] }).BracketFail(),
            Concave concave =>
                from geometry in subject.Collection(conditions.Tolerances)
                let points = GeometryFactory.Default.CreateMultiPointFromCoords(geometry.Coordinates)
                from hull in IO.lift(concave.Criterion.Hull(points, concave.Limit, concave.Holes))
                from polygon in IO.lift(hull.IsEmpty ? Fault.Of(RhinoReason.Missing, hull.GeometryType) : Conversions.Cast<Polygon>(hull))
                from curves in Calls.Many<Curve>(() => polygon.Shell.Cons(toSeq(polygon.Holes)).Map(ring => new PolylineCurve(subject.Ring(ring))))
                select new Shapes<Curve>(curves),
            Cells { Width: var width, Height: var height } =>
                from sites in subject.Sites(conditions.Tolerances)
                from present in IO.lift(Fault.Unless(!sites.IsEmpty, RhinoReason.Missing, nameof(PlanarFigure.Points)))
                from valid in IO.lift(Fault.Unless(width is { IsValid: true, IsIncreasing: true } && height is { IsValid: true, IsIncreasing: true }, RhinoReason.Invalid, (width, height)))
                let envelope = new Envelope(width.T0, width.T1, height.T0, height.T1)
                let first = sites.Map(static (at, index) => (At: at, Index: index)).DistinctBy(static site => site.At)
                    .ToFrozenDictionary(static site => site.At, static site => site.Index)
                from covered in IO.lift(Calls.Each(sites, (site, index) => Fault.Unless(envelope.Covers(site), RhinoReason.OutOfRange, subject.Points[index], index)
                    .Bind(_ => Fault.Unless(first[site] == index, RhinoReason.Repeated, subject.Points[index], index))))
                let builder = new VoronoiDiagramBuilder { ClipEnvelope = envelope, Tolerance = conditions.Tolerances.Absolute }
                from sited in IO.lift(() => builder.SetSites([.. sites]))
                let cells = builder.GetDiagram(GeometryFactory.Default).Geometries.OfType<Polygon>().ToFrozenDictionary(static cell => (Coordinate)cell.UserData)
                from rings in IO.lift(Calls.Each(sites, (at, index) => cells.TryGetValue(at, out Polygon? cell)
                    ? subject.Ring(cell.Shell)
                    : Fin.Fail<Polyline>(Fault.Of(RhinoReason.Repeated, subject.Points[index], index))))
                from curves in Shapes<Curve>.Converted(rings, static ring => new PolylineCurve(ring))
                select curves,
        };
}

public readonly union RailCuts(Seq<Line>, Seq<(double Inner, double Outer)>, Spacing);

public sealed record RailOutlineShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<(double Inner, double Outer, Line Line)> Cuts { get; init; }
}

public sealed record RailOutlines(RailCuts Cuts) : IOperation<(Curve Inner, Curve Outer), RailOutlineShapes> {
    public Option<Seq<(int From, int To)>> Spans { get; init; }

    public IO<RailOutlineShapes> Run(Conditions conditions, (Curve Inner, Curve Outer) subject)
        => Calls.OnGeometry([subject.Inner, subject.Outer], (Cuts switch {
            Seq<Line> lines => Calls.Each(lines.Map((line, index) =>
                from inner in Crossing(conditions, subject.Inner, line, line.From, index)
                from outer in Crossing(conditions, subject.Outer, line, line.To, index)
                select (Inner: inner, Outer: outer))),
            Seq<ValueTuple<double, double>> places => IO.pure(places),
            Spacing spacing => IO.lift(() => spacing.On(conditions.Tolerances, subject.Inner))
                .Bind(stations => Calls.Each(stations.Map((station, index) => Squared(conditions, subject, station, index)))),
            null => IO.fail<Seq<(double Inner, double Outer)>>(Fault.Of(RhinoReason.Missing, nameof(RailCuts))),
        }).Bind(places => Outlined(conditions, subject, places)));

    private static IO<(double Inner, double Outer)> Squared(Conditions conditions, (Curve Inner, Curve Outer) rails, double station, int index)
        => from square in IO.lift(() => {
            (Point3d foot, Vector3d tangent) = (rails.Inner.PointAt(station), rails.Inner.TangentAt(station));
            return rails.Outer.Parameter(foot).Map(rails.Outer.PointAt).Map(near => new Line(foot, near - foot - (near - foot) * tangent * tangent))
                .Bind(line => Fault.Unless(line.IsValid, RhinoReason.Invalid, line, index).Map(_ => line));
        })
           from outer in Crossing(conditions, rails.Outer, square, square.To, index)
           select (station, outer);

    private IO<RailOutlineShapes> Outlined(Conditions conditions, (Curve Inner, Curve Outer) rails, Seq<(double Inner, double Outer)> places)
        => from cuts in IO.lift(() => Calls.Each(places, (at, index) =>
                from within in Fault.Unless(rails.Inner.Domain.IncludesParameter(at.Inner) && rails.Outer.Domain.IncludesParameter(at.Outer), RhinoReason.OutOfRange, at, index)
                let line = new Line(rails.Inner.PointAt(at.Inner), rails.Outer.PointAt(at.Outer))
                from valid in Fault.Unless(line.IsValid, RhinoReason.Invalid, line, index)
                select (at.Inner, at.Outer, Line: line)))
           from chosen in IO.lift(Spans.Match(
                Some: given => Calls.Each(given, (span, index) =>
                    Fault.Unless(span.From != span.To && span.From >= 0 && span.From < cuts.Count && span.To >= 0 && span.To < cuts.Count,
                        RhinoReason.OutOfRange, span, index).Map(_ => span)),
                None: () => {
                    Seq<int> ordered = toSeq(cuts.Index().OrderBy(static cut => cut.Item.Inner).Select(static cut => cut.Index)).Strict();
                    return ordered.Zip(ordered.Tail, static (first, second) => (From: first, To: second));
                }))
           from aligned in IO.lift(() => rails.Outer.IsClosed && Curve.DoDirectionsMatch(rails.Inner, rails.Outer))
           from outlines in Scopes.Transfer(chosen.Map((span, index) => (First: cuts[span.From], Last: cuts[span.To], Span: span, Index: index))
                .Map(row => (from inner in Scopes.Acquired(Between(rails.Inner, row.First.Inner, row.Last.Inner, backward: false))
                             from outer in Scopes.Acquired(Between(rails.Outer, row.Last.Outer, row.First.Outer, backward: aligned))
                             from closed in new CurveCombination.Chained { Closed = true, PreserveDirection = true }.Single(conditions, [inner, outer])
                             select closed).Bracket().MapFail(error => Fault.Of(RhinoReason.Declined, row.Span, row.Index, error))))
           select new RailOutlineShapes(outlines) { Sources = chosen.Map(static span => Seq(span.From, span.To)).Strict(), Cuts = cuts };

    private static IO<Curve> Between(Curve rail, double start, double end, bool backward)
        => IO.lift(() => rail.IsClosed ? backward : start > end)
            .Bind(reverse => Scopes.Transfer(Calls.Of(() => reverse ? rail.Trim(end, start) : rail.Trim(start, end)), piece =>
                when(reverse, Calls.Accepted(piece.Reverse)).As().Map(_ => piece)));

    private static IO<double> Crossing(Conditions conditions, Curve rail, Line cut, Point3d end, int index)
        => new CurveCrossing(cut).Run(conditions, rail)
            .Bind(crossed => IO.lift(() => crossed.Nearest(rail, end).Map(static hit => hit.Parameter)
                .MapFail(missing => Fault.Of(RhinoReason.Missing, cut, index, missing))));
}
