using NetTopologySuite.Algorithm;
using NetTopologySuite.Algorithm.Construct;
using NetTopologySuite.Algorithm.Hull;
using NetTopologySuite.Geometries;
using NetTopologySuite.Triangulate;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Planar;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ConcaveCriterion {
    public sealed record EdgeLength(double Maximum) : ConcaveCriterion;

    public sealed record EdgeLengthRatio(double Maximum) : ConcaveCriterion;

    public sealed record Alpha(double Radius) : ConcaveCriterion;
}

public closed record PlanarBoundary : IOperation<PlanarSubject, Shapes<Curve>> {

    // --- [CASES]

    public sealed record Convex : PlanarBoundary;

    public sealed record Concave(ConcaveCriterion Criterion) : PlanarBoundary {
        public bool Holes { get; init; }
    }

    public sealed record Cells(Interval Width, Interval Height) : PlanarBoundary;

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, PlanarSubject subject)
        => this switch {
            Convex =>
                (from geometry in subject.Collection(conditions.Tolerances)
                 from result in Products.Of(() => (PolylineCurve.CreateConvexHull2d(
                     [.. geometry.Coordinates.Select(static at => new Point2d(at.X, at.Y))], out int[] vertices), vertices))
                 from hull in Products.Acquired(IO.pure(result.Value))
                 from placed in Products.Accepted(() => hull.Transform(Transform.PlaneToPlane(Plane.WorldXY, subject.Plane)))
                 select new Shapes<Curve>(hull) { Sources = [toSeq(result.Out)] }).BracketFail(),
            Concave concave =>
                from geometry in subject.Collection(conditions.Tolerances)
                let points = GeometryFactory.Default.CreateMultiPointFromCoords(geometry.Coordinates)
                from hull in IO.lift<NetTopologySuite.Geometries.Geometry>(concave.Criterion switch {
                    ConcaveCriterion.EdgeLength { Maximum: >= 0d and < double.PositiveInfinity and var length } => Fin.Succ(ConcaveHull.ConcaveHullByLength(points, length, concave.Holes)),
                    ConcaveCriterion.EdgeLengthRatio { Maximum: >= 0d and <= 1d and var ratio } => Fin.Succ(ConcaveHull.ConcaveHullByLengthRatio(points, ratio, concave.Holes)),
                    ConcaveCriterion.Alpha { Radius: >= 0d and < double.PositiveInfinity and var radius } => Fin.Succ(ConcaveHull.AlphaShape(points, radius, concave.Holes)),
                    ConcaveCriterion.EdgeLength or ConcaveCriterion.EdgeLengthRatio or ConcaveCriterion.Alpha =>
                        Fin.Fail<NetTopologySuite.Geometries.Geometry>(Fault.Of(RhinoReason.OutOfRange, concave.Criterion)),
                })
                from polygon in IO.lift(hull.IsEmpty
                    ? Fin.Fail<Polygon>(Fault.Of(RhinoReason.Missing, hull.GeometryType))
                    : Conversions.Cast<Polygon>(hull))
                from curves in Products.Many<Curve>(() => polygon.Shell.Cons(toSeq(polygon.Holes)).Map(ring => new PolylineCurve(subject.Ring(ring))))
                select new Shapes<Curve>(curves),
            Cells { Width: var width, Height: var height } =>
                from sites in subject.Sites(conditions.Tolerances)
                from present in IO.lift(Fault.Unless(!sites.IsEmpty, RhinoReason.Missing, nameof(PlanarSubject.Points)))
                from valid in IO.lift(Fault.Unless(width.IsIncreasing && height.IsIncreasing, RhinoReason.Invalid, (width, height)))
                let envelope = new Envelope(width.T0, width.T1, height.T0, height.T1)
                let first = sites.Map(static (at, index) => (At: at, Index: index)).DistinctBy(static site => site.At)
                    .ToFrozenDictionary(static site => site.At, static site => site.Index)
                from covered in IO.lift(Products.Each(sites, (site, index) => Fault.Unless(envelope.Covers(site), RhinoReason.OutOfRange, subject.Points[index], index)
                    .Bind(_ => Fault.Unless(first[site] == index, RhinoReason.Repeated, subject.Points[index], index))))
                let builder = new VoronoiDiagramBuilder { ClipEnvelope = envelope, Tolerance = conditions.Tolerances.Absolute }
                from sited in IO.lift(() => builder.SetSites([.. sites]))
                let cells = builder.GetDiagram(GeometryFactory.Default).Geometries.OfType<Polygon>().ToFrozenDictionary(static cell => (Coordinate)cell.UserData)
                from rings in IO.lift(Products.Each(sites, (at, index) => cells.TryGetValue(at, out Polygon? cell)
                    ? subject.Ring(cell.Shell)
                    : Fin.Fail<Polyline>(Fault.Of(RhinoReason.Repeated, subject.Points[index], index))))
                from curves in Products.Many<Curve>(() => rings.Map(static ring => new PolylineCurve(ring)))
                select new Shapes<Curve>(curves) { Sources = sites.Map(static (_, index) => Seq(index)).Strict() },
        };
}

public closed record PlanarEnclosure {
    public sealed record Rectangle(Rectangle3d Bounds) : PlanarEnclosure;

    public sealed record Segment(Line Line) : PlanarEnclosure;

    public sealed record Single(Point3d Location) : PlanarEnclosure;

    public sealed record Triangle(Triangle3d Bounds) : PlanarEnclosure;

    public static IO<PlanarEnclosure> LeastArea(Tolerances tolerances, PlanarSubject subject)
        => subject.Collection(tolerances).Bind(geometry => IO.lift(Enclosure(subject, MinimumAreaRectangle.GetMinimumRectangle(geometry))));

    public static IO<(Line Diameter, Line Support, PlanarEnclosure Rectangle)> LeastWidth(Tolerances tolerances, PlanarSubject subject)
        => from geometry in subject.Collection(tolerances)
           let diameter = new MinimumDiameter(geometry)
           from rectangle in IO.lift(Enclosure(subject, diameter.GetMinimumRectangle()))
           select (subject.Segment(diameter.Diameter), subject.Segment(diameter.SupportingSegment), rectangle);

    public static IO<PlanarEnclosure> LeastTriangle(Tolerances tolerances, PlanarSubject subject)
        => subject.Collection(tolerances).Bind(collection => IO.lift(collection.ConvexHull() switch {
            Polygon { IsEmpty: false } hull => Triangle3d.TrySmallestEnclosingTriangle(hull.Shell.Coordinates.Select(static at => new Point2d(at.X, at.Y)), tolerances.Absolute, out Triangle3d flat)
                ? Fin.Succ<PlanarEnclosure>(new Triangle(new Triangle3d(
                    subject.Plane.PointAt(flat.A.X, flat.A.Y), subject.Plane.PointAt(flat.B.X, flat.B.Y), subject.Plane.PointAt(flat.C.X, flat.C.Y))))
                : Fault.Of(RhinoReason.Declined, collection.NumPoints),
            var degenerate => Enclosure(subject, degenerate),
        }));

    private static Fin<PlanarEnclosure> Enclosure(PlanarSubject subject, NetTopologySuite.Geometries.Geometry enclosure)
        => enclosure switch {
            Polygon { IsEmpty: false } polygon => Rectangle3d.CreateFromPolyline(subject.Ring(polygon.Shell)) switch {
                { IsValid: true } rectangle => new Rectangle(rectangle),
                _ => Fault.Of(RhinoReason.Declined, polygon.GeometryType),
            },
            LineString { NumPoints: 2 } segment => new Segment(subject.Segment(segment)),
            NetTopologySuite.Geometries.Point { IsEmpty: false } point => new Single(subject.World(point.Coordinate)),
            _ => Fault.Of(enclosure.IsEmpty ? RhinoReason.Missing : RhinoReason.Mismatched, enclosure.GeometryType),
        };
}

public closed record FittedCircle {
    public sealed record Inscribed : FittedCircle;

    public sealed record Empty : FittedCircle {
        public Seq<PlanarRegion> Within { get; init; }
    }

    public sealed record Enclosing : FittedCircle;

    public IO<(Circle Circle, Seq<Point3d> Touching)> Run(Conditions conditions, PlanarSubject subject)
        => this switch {
            Inscribed => subject.Polygonal(conditions.Tolerances)
                .Bind(region => IO.lift(Radius(subject, MaximumInscribedCircle.GetRadiusLine(region, conditions.Tolerances.Absolute)))),
            Empty { Within: var within } =>
                from obstacles in subject.Collection(conditions.Tolerances)
                from radius in within.IsEmpty
                    ? IO.pure(LargestEmptyCircle.GetRadiusLine(obstacles, conditions.Tolerances.Absolute))
                    : new PlanarSubject(subject.Plane) { Regions = within }.Polygonal(conditions.Tolerances)
                        .Map(boundary => LargestEmptyCircle.GetRadiusLine(obstacles, boundary, conditions.Tolerances.Absolute))
                from circle in IO.lift(Radius(subject, radius))
                select circle,
            Enclosing =>
                from geometry in subject.Collection(conditions.Tolerances)
                let coordinates = geometry.Coordinates
                from result in Products.Accepted(() => (Circle.TrySmallestEnclosingCircle(coordinates.Select(static at => new Point2d(at.X, at.Y)),
                    conditions.Tolerances.Absolute, out Circle flat, out int[] indices), (Flat: flat, Indices: indices)))
                select (new Circle(subject.Plane with { Origin = subject.Plane.PointAt(result.Flat.Center.X, result.Flat.Center.Y) }, result.Flat.Radius),
                    toSeq(result.Indices).Map(index => subject.World(coordinates[index])).Strict()),
        };

    private static Fin<(Circle Circle, Seq<Point3d> Touching)> Radius(PlanarSubject subject, LineString radius)
        => Fault.Unless(radius.NumPoints == 2 && radius.Length > 0d, RhinoReason.Declined, radius.Length)
            .Map(_ => (new Circle(subject.Plane with { Origin = subject.World(radius.GetCoordinateN(0)) }, radius.Length), Seq(subject.World(radius.GetCoordinateN(1)))));
}
