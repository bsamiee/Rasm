using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RectangleCorner {
    public sealed record Sharp : RectangleCorner;

    public sealed record Round(double Radius) : RectangleCorner;

    public sealed record Conic(double Rho) : RectangleCorner;
}

public closed record CurveForm : IOperation<Plane, Shapes<Curve>> {

    // --- [CASES]

    public sealed record Circular(double Radius) : CurveForm;

    public sealed record Elliptic(double First, double Second) : CurveForm {
        public Option<Interval> Angles { get; init; }
    }

    public sealed record Rectangle(Interval Width, Interval Height) : CurveForm {
        public RectangleCorner Corner { get; init; } = new RectangleCorner.Sharp();
    }

    public sealed record Polygon(int Sides, double Radius) : CurveForm {
        public bool Circumscribed { get; init; }

        public Option<double> StarRadius { get; init; }
    }

    public sealed record Spiral(double Pitch, double Turns, double StartRadius, double EndRadius) : CurveForm {
        public Option<(Curve Rail, int PointsPerTurn)> Around { get; init; }

        public Option<Interval> Within { get; init; }

        public Option<Point3d> RadiusPoint { get; init; }
    }

    public sealed record Text(string Content, string Font, double Height) : CurveForm {
        public System.Drawing.FontStyle Style { get; init; }

        public bool CloseLoops { get; init; }

        public double SmallCaps { get; init; } = 1d;
    }

    public sealed record Arcs(ArcChain Chain) : CurveForm {
        public double Scale { get; init; } = 1d;
    }

    public sealed record Analytic(AnalyticCurve Curve) : CurveForm;

    public sealed record Conic(RationalQuadratic Segment) : CurveForm;

    public sealed record Hermite(HermiteSpline Spline) : CurveForm;

    public sealed record Function(Func<double, Point3d> Point, Interval Domain) : CurveForm {
        public Seq<double> Breaks { get; init; }
    }

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, Plane frame)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)).Bind<Seq<Curve>>(_ => this switch {
            Circular { Radius: var radius } => Products.Many<Curve>(() => [NurbsCurve.CreateFromCircle(new Circle(frame, radius))]),
            Elliptic { First: var first, Second: var second, Angles: var angles } => angles.Match(
                Some: sweep =>
                    (from arc in Products.Acquired(Products.Of<Curve>(() => NurbsCurve.CreateFromArc(new Arc(new Circle(frame, 1d), sweep))))
                     from scaled in Products.Accepted(() => arc.Transform(Transform.Scale(frame, first, second, 1d)))
                     select Seq(arc)).BracketFail(),
                None: () => Products.Many<Curve>(() => [NurbsCurve.CreateFromEllipse(new Ellipse(frame, first, second))])),
            Rectangle rectangle => Products.Many<Curve>(() => {
                Rectangle3d bounds = new(frame, rectangle.Width, rectangle.Height);
                return [rectangle.Corner switch {
                    RectangleCorner.Sharp => new PolylineCurve(bounds.ToPolyline()),
                    RectangleCorner.Round round => Curve.CreateArcCornerRectangle(bounds, round.Radius),
                    RectangleCorner.Conic conic => Curve.CreateConicCornerRectangle(bounds, conic.Rho),
                }];
            }),
            Polygon { Circumscribed: true, StarRadius.IsSome: true } => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, this)),
            Polygon { Sides: < 3 } => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.OutOfRange, this)),
            Polygon polygon => Products.Many<Curve>(() => {
                Circle circle = new(frame, polygon.Radius);
                return [new PolylineCurve(polygon.StarRadius.Match(
                    Some: inner => Polyline.CreateStarPolygon(circle, inner, polygon.Sides),
                    None: () => polygon.Circumscribed ? Polyline.CreateCircumscribedPolygon(circle, polygon.Sides) : Polyline.CreateInscribedPolygon(circle, polygon.Sides)))];
            }),
            Spiral { Around.IsNone: true, Within.IsSome: true } => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, this)),
            Spiral spiral => spiral.Around.Match(
                Some: rail => Products.OnGeometry([rail.Rail],
                    from domain in IO.lift(() => rail.Rail.Domain)
                    let span = spiral.Within.IfNone(domain)
                    from valid in IO.lift(Fault.Unless(rail.PointsPerTurn > 4 && span.IsIncreasing && domain.IncludesInterval(span), RhinoReason.OutOfRange, (span, rail.PointsPerTurn)))
                    from curve in Products.Of<Curve>(() => NurbsCurve.CreateSpiral(rail.Rail, span.T0, span.T1, spiral.RadiusPoint.IfNone(frame.Origin + frame.XAxis),
                        spiral.Pitch, spiral.Turns, spiral.StartRadius, spiral.EndRadius, rail.PointsPerTurn))
                    select Seq(curve)),
                None: () => Products.Many<Curve>(() => [NurbsCurve.CreateSpiral(frame.Origin, frame.ZAxis, spiral.RadiusPoint.IfNone(frame.Origin + frame.XAxis),
                    spiral.Pitch, spiral.Turns, spiral.StartRadius, spiral.EndRadius)])),
            Text { Content: var content, Font: var font, Height: var height, Style: var style, CloseLoops: var loops, SmallCaps: var caps } =>
                Products.Many(() => Curve.CreateTextOutlines(content, font, height, (int)style, loops, frame, caps, conditions.Tolerances.Absolute)),
            Arcs { Chain.Arcs: var arcs, Scale: var scale } => arcs.Map(arc => Placed(frame, arc, scale)).Strict() switch {
                [var only] => Products.Many<Curve>(() => [new ArcCurve(only)]),
                var placed =>
                    (from joined in Products.Acquired(IO.lift(static () => new PolyCurve()))
                     from appended in Products.Accepted(() => placed.ForAll(joined.Append))
                     from valid in Products.Many<Curve>(() => [joined])
                     select valid).BracketFail(),
            },
            Analytic { Curve: var analytic } => Traced(conditions, t => analytic.At(t).ToPoint3d(frame), analytic.Joins).Map(static traced => Seq<Curve>(traced)),
            Conic { Segment: var segment } => Lowered(() => new BezierCurve([
                    new Point4d(segment.Start.ToPoint3d(frame)), new Point4d(segment.Apex.ToPoint3d(frame)) * segment.Weight, new Point4d(segment.End.ToPoint3d(frame))]))
                .Map(static lowered => Seq<Curve>(lowered)),
            Hermite { Spline.Spans: var spans } => Appended(spans.Map(span => Lowered(() => new BezierCurve([
                    span.Start.ToPoint3d(frame), span.StartControl.ToPoint3d(frame), span.EndControl.ToPoint3d(frame), span.End.ToPoint3d(frame)]))))
                .Map(static lowered => Seq<Curve>(lowered)),
            Function { Point: var point, Domain: var domain, Breaks: var breaks } =>
                from ordered in IO.lift(Fault.Unless(domain.IsIncreasing, RhinoReason.OutOfRange, domain)
                    .Bind(_ => Products.Each(breaks, (at, index) => Fault.Unless(domain.IncludesParameter(at, strict: true)
                        && (index is 0 || breaks[index - 1] < at), RhinoReason.OutOfRange, (domain, at), index))))
                let placed = Transform.PlaneToPlane(Plane.WorldXY, frame)
                from traced in Traced(conditions, t => placed * point(t), domain.T0.Cons(breaks).Add(domain.T1))
                select Seq<Curve>(traced),
        }).Map(static curves => new Shapes<Curve>(curves));

    // --- [TRACING]

    internal static IO<NurbsCurve> Traced(Conditions conditions, Func<double, Point3d> point, Seq<double> joins) {
        var trace = new Deformed<NurbsCurve>(new Morph.Function(at => point(at.X))).Stepped(conditions);
        return Appended(joins.Zip(joins.Tail, (start, end) => Products.Transfer(Products.Of(() => {
            using LineCurve span = new(new Line(new Point3d(start, 0d, 0d), new Point3d(end, 0d, 0d)), start, end);
            return span.ToNurbsCurve();
        }), trace.Run)));
    }

    private static IO<NurbsCurve> Lowered(Func<BezierCurve> make) => use(make).Bind(static bezier => Products.Of(bezier.ToNurbsCurve)).Bracket();

    private static IO<NurbsCurve> Appended(Seq<IO<NurbsCurve>> pieces)
        => pieces switch {
            [] => IO.fail<NurbsCurve>(Fault.Of(RhinoReason.Missing, nameof(pieces))),
            [var only] => only,
            _ => Products.Transfer(pieces[0], first =>
                (from rest in Products.Acquired(Products.Transfer(pieces.Tail))
                 from appended in Products.Accepted(() => rest.ForAll(first.Append))
                 from valid in IO.lift(first.IsValidWithLog(out string log) ? Fin.Succ(unit) : Fin.Fail<Unit>(Fault.Of(RhinoReason.Invalid, first.ObjectType, inner: Error.New(log))))
                 select first).Bracket()),
        };

    private static Arc Placed(Plane frame, CircularArc arc, double scale) {
        double turn = double.CopySign(1d, arc.Sweep);
        double start = turn * (arc.Start - arc.Center).Phase;
        return new Arc(
            new Circle(new Plane(frame.PointAt(arc.Center.Real * scale, arc.Center.Imaginary * scale), frame.XAxis, frame.YAxis * turn), arc.Circle.Radius * scale),
            new Interval(start, start + double.Abs(arc.Sweep)));
    }
}
