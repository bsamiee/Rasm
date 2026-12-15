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

    internal Fin<Func<MultiPoint, bool, NetTopologySuite.Geometries.Geometry>> Hull
        => this switch {
            EdgeLength { Maximum: >= 0d and < double.PositiveInfinity and var maximum } => fun((MultiPoint points, bool holes) => ConcaveHull.ConcaveHullByLength(points, maximum, holes)),
            EdgeLengthRatio { Maximum: >= 0d and <= 1d and var ratio } => fun((MultiPoint points, bool holes) => ConcaveHull.ConcaveHullByLengthRatio(points, ratio, holes)),
            Alpha { Radius: >= 0d and < double.PositiveInfinity and var radius } => fun((MultiPoint points, bool holes) => ConcaveHull.AlphaShape(points, radius, holes)),
            EdgeLength or EdgeLengthRatio or Alpha => Fault.Of(RhinoReason.OutOfRange, this),
        };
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
        => (this switch {
            Convex => PlanarCoordinates.Analyzed(
                subject,
                () => PlanarCoordinates.Collection(conditions.Tolerances, subject),
                collection => Fin.Succ(toSeq(collection.Coordinates).Map(static at => new Point2d(at.X, at.Y)).ToArray())).Bind(points =>
                (from hull in Products.Acquired(Products.Of(() => PolylineCurve.CreateConvexHull2d(points, out _)))
                 from placed in Products.Accepted(() => hull.Transform(Transform.PlaneToPlane(Plane.WorldXY, subject.Plane)))
                 select Seq<Curve>(hull)).BracketFail()),
            Concave { Criterion: var criterion, Holes: var holes } => PlanarCoordinates.Analyzed(
                subject,
                () =>
                    from hull in IO.lift(criterion.Hull)
                    from collection in PlanarCoordinates.Collection(conditions.Tolerances, subject)
                    select (Hull: hull, Points: PlanarCoordinates.Factory.CreateMultiPointFromCoords(collection.Coordinates)),
                input => input.Hull(input.Points, holes) switch {
                    Polygon { IsEmpty: false } polygon => Fin.Succ(PlanarCoordinates.Ring(subject.Plane, polygon.Shell).Cons(toSeq(polygon.Holes).Map(hole => PlanarCoordinates.Ring(subject.Plane, hole)))),
                    var other => Fin.Fail<Seq<Polyline>>(Fault.Of(other.IsEmpty ? RhinoReason.Missing : RhinoReason.Mismatched, other.GeometryType)),
                }).Bind(static rings => Products.Many<Curve>(() => rings.Map(static ring => new PolylineCurve(ring)))),
            Cells { Width: var width, Height: var height } =>
                from envelope in IO.lift(() => Fault.Unless(subject.Plane.IsValid && width.IsIncreasing && height.IsIncreasing, RhinoReason.Invalid, (subject.Plane, width, height))
                    .Map(_ => new Envelope(width.T0, width.T1, height.T0, height.T1)))
                from sites in IO.lift(Products.Each(subject.Points, (site, index) =>
                    from at in PlanarCoordinates.Local(conditions.Tolerances, subject.Plane, site, index)
                    from covered in Fault.Unless(envelope.Covers(at), RhinoReason.OutOfRange, site, index)
                    select at))
                from cells in IO.lift(() => {
                    VoronoiDiagramBuilder builder = new() { ClipEnvelope = envelope, Tolerance = conditions.Tolerances.Absolute };
                    builder.SetSites([.. sites]);
                    return builder.GetDiagram(PlanarCoordinates.Factory).Geometries.OfType<Polygon>().ToFrozenDictionary(static cell => (Coordinate)cell.UserData);
                })
                let first = sites.Map(static (at, index) => (At: at, Index: index)).DistinctBy(static site => site.At).ToFrozenDictionary(static site => site.At, static site => site.Index)
                from rings in IO.lift(Products.Each(sites, (at, index) => first[at] == index && cells.TryGetValue(at, out Polygon? cell)
                    ? PlanarCoordinates.Ring(subject.Plane, cell.Shell)
                    : Fin.Fail<Polyline>(Fault.Of(RhinoReason.Repeated, subject.Points[index], index))))
                from curves in Products.Many<Curve>(() => rings.Map(static ring => new PolylineCurve(ring)))
                select curves,
        }).Map(static curves => new Shapes<Curve>(curves));
}

public closed record PlanarEnclosure {
    public sealed record Rectangle(Rectangle3d Bounds) : PlanarEnclosure;

    public sealed record Segment(Line Line) : PlanarEnclosure;

    public sealed record Single(Point3d Location) : PlanarEnclosure;

    public static IO<PlanarEnclosure> LeastArea(Tolerances tolerances, PlanarSubject subject)
        => PlanarCoordinates.Analyzed(subject, () => PlanarCoordinates.Collection(tolerances, subject), geometry => Enclosure(subject.Plane, MinimumAreaRectangle.GetMinimumRectangle(geometry)));

    public static IO<(Line Diameter, Line Support, PlanarEnclosure Rectangle)> LeastWidth(Tolerances tolerances, PlanarSubject subject)
        => PlanarCoordinates.Analyzed(subject, () => PlanarCoordinates.Collection(tolerances, subject).Map(static geometry => new MinimumDiameter(geometry)), diameter =>
            Enclosure(subject.Plane, diameter.GetMinimumRectangle())
                .Map(rectangle => (Diameter: PlanarCoordinates.Segment(subject.Plane, diameter.Diameter), Support: PlanarCoordinates.Segment(subject.Plane, diameter.SupportingSegment), Rectangle: rectangle)));

    private static Fin<PlanarEnclosure> Enclosure(Plane plane, NetTopologySuite.Geometries.Geometry enclosure)
        => enclosure switch {
            Polygon { IsEmpty: false, Shell.Coordinates: [var corner, var along, var opposite, ..] } => new Rectangle(new Rectangle3d(
                new Plane(
                    PlanarCoordinates.World(plane, corner),
                    PlanarCoordinates.World(plane, along) - PlanarCoordinates.World(plane, corner),
                    Vector3d.CrossProduct(plane.ZAxis, PlanarCoordinates.World(plane, along) - PlanarCoordinates.World(plane, corner))),
                PlanarCoordinates.World(plane, corner),
                PlanarCoordinates.World(plane, opposite))),
            LineString { NumPoints: 2 } segment => new Segment(PlanarCoordinates.Segment(plane, segment)),
            NetTopologySuite.Geometries.Point { IsEmpty: false } point => new Single(PlanarCoordinates.World(plane, point.Coordinate)),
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
            Inscribed => PlanarCoordinates.Analyzed(
                subject,
                () =>
                    from present in IO.lift(Fault.Unless(!subject.Regions.IsEmpty, RhinoReason.Missing, nameof(PlanarSubject.Regions)))
                    from shapes in Products.Each(subject.Regions.Map((region, index) => PlanarCoordinates.Shape(conditions.Tolerances, subject.Plane, region, index)))
                    select PlanarCoordinates.Factory.CreateMultiPolygon([.. shapes]),
                polygonal => Radius(subject.Plane, MaximumInscribedCircle.GetRadiusLine(polygonal, conditions.Tolerances.Absolute))),
            Empty { Within: var within } => PlanarCoordinates.Analyzed(
                subject,
                () =>
                    from obstacles in PlanarCoordinates.Collection(conditions.Tolerances, subject)
                    from boundary in Products.Each(within.Map((region, index) => PlanarCoordinates.Shape(conditions.Tolerances, subject.Plane, region, index)))
                    select (Obstacles: obstacles, Boundary: PlanarCoordinates.Factory.CreateMultiPolygon([.. boundary])),
                input => Radius(subject.Plane, LargestEmptyCircle.GetRadiusLine(input.Obstacles, input.Boundary, conditions.Tolerances.Absolute))),
            Enclosing => PlanarCoordinates.Analyzed(
                subject,
                () => PlanarCoordinates.Collection(conditions.Tolerances, subject).Map(static collection => toSeq(collection.Coordinates).Strict()),
                coordinates => Circle.TrySmallestEnclosingCircle(coordinates.Map(static at => new Point2d(at.X, at.Y)), conditions.Tolerances.Absolute, out Circle flat, out int[] indices)
                    ? Fin.Succ((Circle: new Circle(subject.Plane with { Origin = subject.Plane.PointAt(flat.Center.X, flat.Center.Y) }, flat.Radius),
                        Touching: toSeq(indices).Map(index => PlanarCoordinates.World(subject.Plane, coordinates[index])).Strict()))
                    : Fin.Fail<(Circle Circle, Seq<Point3d> Touching)>(Fault.Of(RhinoReason.Declined, coordinates.Count))),
        };

    private static Fin<(Circle Circle, Seq<Point3d> Touching)> Radius(Plane plane, LineString radius) {
        Line line = PlanarCoordinates.Segment(plane, radius);
        return (Circle: new Circle(plane with { Origin = line.From }, line.Length), Touching: Seq(line.To));
    }
}
