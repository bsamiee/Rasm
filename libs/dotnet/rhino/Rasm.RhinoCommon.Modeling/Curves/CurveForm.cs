using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveForm : ISingleOperation<Plane, Curve> {
    public sealed record Placed(CurveShape Shape) : CurveForm {
        public double Scale { get; init; } = 1d;
    }

    public sealed record RoundedRectangle(Interval Width, Interval Height, double Radius) : CurveForm;

    public sealed record ConicRectangle(Interval Width, Interval Height, double Rho) : CurveForm;

    public sealed record Polygon(int Sides, double Radius) : CurveForm {
        public bool Circumscribed { get; init; }

        public Option<double> StarRadius { get; init; }
    }

    public sealed record Spiral(double Pitch, double Turns, double StartRadius, double EndRadius) : CurveForm {
        public Option<(Curve Rail, int PointsPerTurn)> Around { get; init; }

        public Option<Interval> Within { get; init; }

        public Option<Point3d> RadiusPoint { get; init; }
    }

    public sealed record Function(Func<double, Point3d> Point, Interval Domain) : CurveForm {
        public Seq<double> Breaks { get; init; }
    }

    public IO<Curve> Run(Conditions conditions, Plane frame)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)).Bind(_ => this switch {
            Placed { Shape: var shape, Scale: var scale } =>
                shape.Drawn(conditions, Transform.PlaneToPlane(Plane.WorldXY, frame) * Transform.Scale(Point3d.Origin, scale)),
            RoundedRectangle { Width: var width, Height: var height, Radius: var radius } =>
                Calls.Of(() => Curve.CreateArcCornerRectangle(new Rectangle3d(frame, width, height), radius)),
            ConicRectangle { Width: var width, Height: var height, Rho: var rho } =>
                Calls.Of(() => Curve.CreateConicCornerRectangle(new Rectangle3d(frame, width, height), rho)),
            Polygon { Circumscribed: true, StarRadius.IsSome: true } => IO.fail<Curve>(Fault.Of(RhinoReason.Unsupported, this)),
            Polygon { Sides: < 3 } => IO.fail<Curve>(Fault.Of(RhinoReason.OutOfRange, this)),
            Polygon { Sides: var sides, Radius: var radius, Circumscribed: true } =>
                Calls.Of<Curve>(() => new PolylineCurve(Polyline.CreateCircumscribedPolygon(new Circle(frame, radius), sides))),
            Polygon { Sides: var sides, Radius: var radius, StarRadius: var star } =>
                Calls.Of<Curve>(() => new PolylineCurve(star.Match(
                    Some: inner => Polyline.CreateStarPolygon(new Circle(frame, radius), inner, sides),
                    None: () => Polyline.CreateInscribedPolygon(new Circle(frame, radius), sides)))),
            Spiral { Around.IsNone: true, Within.IsSome: true } => IO.fail<Curve>(Fault.Of(RhinoReason.Unsupported, this)),
            Spiral spiral => spiral.Around.Match(
                Some: rail => Calls.OnGeometry([rail.Rail],
                    from span in IO.lift(() => rail.Rail.Subdomain(spiral.Within))
                    from valid in IO.lift(Fault.Unless(rail.PointsPerTurn > 4, RhinoReason.OutOfRange, rail.PointsPerTurn))
                    from curve in Calls.Of<Curve>(() => NurbsCurve.CreateSpiral(rail.Rail, span.T0, span.T1, spiral.RadiusPoint.IfNone(frame.Origin + frame.XAxis),
                        spiral.Pitch, spiral.Turns, spiral.StartRadius, spiral.EndRadius, rail.PointsPerTurn))
                    select curve),
                None: () => Calls.Of<Curve>(() => NurbsCurve.CreateSpiral(frame.Origin, frame.ZAxis, spiral.RadiusPoint.IfNone(frame.Origin + frame.XAxis),
                    spiral.Pitch, spiral.Turns, spiral.StartRadius, spiral.EndRadius))),
            Function { Point: var point, Domain: var domain, Breaks: var breaks } =>
                from ordered in IO.lift(Fault.Unless(domain is { IsValid: true, IsIncreasing: true }, RhinoReason.OutOfRange, domain)
                    .Bind(_ => Calls.Each(breaks, (at, index) => Fault.Unless(domain.IncludesParameter(at, strict: true)
                        && (index is 0 || breaks[index - 1] < at), RhinoReason.OutOfRange, (domain, at), index))))
                let placed = Transform.PlaneToPlane(Plane.WorldXY, frame)
                from traced in Traced(conditions, t => placed * point(t), domain.T0.Cons(breaks).Add(domain.T1))
                select (Curve)traced,
        });

    internal static IO<NurbsCurve> Traced(Conditions conditions, Func<double, Point3d> point, Seq<double> joins)
        => new Morph.Function(at => point(at.X)).Prepare(conditions).Bind(trace =>
            Appended(joins.Zip(joins.Tail, (start, end) => Scopes.Transfer(Calls.Of(() => {
                using LineCurve span = new(new Line(new Point3d(start, 0d, 0d), new Point3d(end, 0d, 0d)), start, end);
                return span.ToNurbsCurve();
            }), trace.Edited)))).Bracket();

    private static IO<NurbsCurve> Appended(Seq<IO<NurbsCurve>> pieces)
        => pieces switch {
            [] => IO.fail<NurbsCurve>(Fault.Of(RhinoReason.Missing, nameof(pieces))),
            [var only] => only,
            _ => Scopes.Transfer(pieces[0], first => pieces.Tail
                .IterM(next => Scopes.Acquired(next).Bind(piece => Calls.Accepted(() => first.Append(piece))).Bracket())
                .Bind(_ => IO.lift(Calls.Validated<NurbsCurve>(first, first.ObjectType)))),
        };
}

public sealed record TextOutlines(string Content, string Font, double Height) : IOperation<Plane, Shapes<Curve>> {
    public System.Drawing.FontStyle Style { get; init; }

    public bool CloseLoops { get; init; }

    public double SmallCaps { get; init; } = 1d;

    public IO<Shapes<Curve>> Run(Conditions conditions, Plane frame)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame))
            .Bind(_ => Calls.Many(() => Curve.CreateTextOutlines(Content, Font, Height, (int)Style, CloseLoops, frame, SmallCaps, conditions.Tolerances.Absolute)))
            .Map(static outlines => new Shapes<Curve>(outlines));
}
