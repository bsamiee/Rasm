using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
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

    public sealed record Circle(double Radius) : CurveForm;

    public sealed record Ellipse(double First, double Second) : CurveForm {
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
    }

    public sealed record Text(string Content, string Font, double Height) : CurveForm {
        public int Style { get; init; }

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
        => (this switch {
            Circle { Radius: var radius } => Products.Many<Curve>(() => [NurbsCurve.CreateFromCircle(new Rhino.Geometry.Circle(frame, radius))]),
            Ellipse { First: var first, Second: var second, Angles: var angles } => angles.Match(
                Some: sweep =>
                    (from arc in Products.Acquired(Products.Of<Curve>(() => NurbsCurve.CreateFromArc(new Arc(new Rhino.Geometry.Circle(frame, 1d), sweep))))
                     from scaled in Products.Accepted(() => arc.Transform(Transform.Scale(frame, first, second, 1d)))
                     select Seq(arc)).BracketFail(),
                None: () => Products.Many<Curve>(() => [NurbsCurve.CreateFromEllipse(new Rhino.Geometry.Ellipse(frame, first, second))])),
            Rectangle { Width: var width, Height: var height, Corner: var corner } => Products.Many<Curve>(() => [corner switch {
                RectangleCorner.Sharp => new PolylineCurve(new Rectangle3d(frame, width, height).ToPolyline()),
                RectangleCorner.Round { Radius: var radius } => Curve.CreateArcCornerRectangle(new Rectangle3d(frame, width, height), radius),
                RectangleCorner.Conic { Rho: var rho } => Curve.CreateConicCornerRectangle(new Rectangle3d(frame, width, height), rho),
            }]),
            Polygon { Circumscribed: true, StarRadius.IsSome: true } => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, (nameof(Polygon.Circumscribed), nameof(Polygon.StarRadius)))),
            Polygon { Sides: var sides, Radius: var radius, Circumscribed: var circumscribed, StarRadius: var star } => Products.Many<Curve>(() => [new PolylineCurve(star.Match(
                Some: inner => Polyline.CreateStarPolygon(new Rhino.Geometry.Circle(frame, radius), inner, sides),
                None: () => circumscribed
                    ? Polyline.CreateCircumscribedPolygon(new Rhino.Geometry.Circle(frame, radius), sides)
                    : Polyline.CreateInscribedPolygon(new Rhino.Geometry.Circle(frame, radius), sides)))]),
            Spiral { Pitch: var pitch, Turns: var turns, StartRadius: var start, EndRadius: var end, Around: var around } => Products.Many<Curve>(() => [around.Match(
                Some: rail => NurbsCurve.CreateSpiral(rail.Rail, rail.Rail.Domain.T0, rail.Rail.Domain.T1, frame.Origin + frame.XAxis, pitch, turns, start, end, rail.PointsPerTurn),
                None: () => NurbsCurve.CreateSpiral(frame.Origin, frame.ZAxis, frame.Origin + frame.XAxis, pitch, turns, start, end))]),
            Text { Content: var content, Font: var font, Height: var height, Style: var style, CloseLoops: var loops, SmallCaps: var caps } =>
                Products.Many(() => Curve.CreateTextOutlines(content, font, height, style, loops, frame, caps, conditions.Tolerances.Absolute)),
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
                    .Bind(_ => breaks.Map((at, index) => Fault.Unless(domain.T0 < at && at < domain.T1 && (index is 0 || breaks[index - 1] < at), RhinoReason.OutOfRange, (domain, at), index))
                        .Traverse(identity)
                        .As()))
                let placed = Transform.PlaneToPlane(Plane.WorldXY, frame)
                from traced in Traced(conditions, t => placed * point(t), domain.T0.Cons(breaks).Add(domain.T1))
                select Seq<Curve>(traced),
        }).Map(static curves => new Shapes<Curve>(curves));

    // --- [TRACING]

    internal static IO<NurbsCurve> Traced(Conditions conditions, Func<double, Point3d> point, Seq<double> joins)
        => Appended(joins.Zip(joins.Tail, (start, end) =>
            (from line in Products.Acquired(Products.Of<Curve>(() => new LineCurve(new Line(new Point3d(start, 0d, 0d), new Point3d(end, 0d, 0d)), start, end)))
             from traced in new Deformed<Curve>(new Morph.Function(at => point(at.X))).Run(conditions, line)
             from only in traced.Only
             from nurbs in IO.lift(Conversions.Cast<NurbsCurve>(only))
             select nurbs).Bracket()));

    private static IO<NurbsCurve> Lowered(Func<BezierCurve> make) => use(make).Bind(static bezier => Products.Of(bezier.ToNurbsCurve)).Bracket();

    private static IO<NurbsCurve> Appended(Seq<IO<NurbsCurve>> pieces)
        => (from spans in Products.Acquired(Products.Transfer(pieces))
            from joined in EditStage.Geometry<NurbsCurve>().Apply(spans[0], [Step.Of<NurbsCurve>(held => spans.Tail.ForAll(held.Append))])
            select joined).Bracket();

    private static Arc Placed(Plane frame, CircularArc arc, double scale) {
        double turn = double.CopySign(1d, arc.Sweep);
        double start = turn * (arc.Start - arc.Center).Phase;
        return new Arc(
            new Rhino.Geometry.Circle(new Plane(frame.PointAt(arc.Center.Real * scale, arc.Center.Imaginary * scale), frame.XAxis, frame.YAxis * turn), arc.Circle.Radius * scale),
            new Interval(start, start + double.Abs(arc.Sweep)));
    }
}
