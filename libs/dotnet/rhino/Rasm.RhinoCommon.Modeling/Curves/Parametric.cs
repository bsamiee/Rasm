using Rasm.Geometry;
using Rasm.RhinoCommon.Document.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ParametricCurve {
    private ParametricCurve(Func<double, Point3d> point, Seq<double> joins) => (Point, Joins) = (point, joins);
    public Func<double, Point3d> Point { get; }
    internal Seq<double> Joins { get; }

    public IO<NurbsCurve> ToNurbs(Tolerances tolerances) => CurveLowerings.Traced(Point, Joins, tolerances);

    public sealed record Function : ParametricCurve {
        private Function(Func<double, Point3d> map, Seq<double> joins) : base(map, joins) { }

        public static Fin<Function> Validated(Func<double, Point3d> map, Interval domain, Seq<double> breaks)
            => AscendingParameters.Validated(domain.T0.Cons(breaks).Add(domain.T1)).Map(joins => new Function(map, joins.Values));
    }

    public sealed record Involute : ParametricCurve {
        private Involute(Curve baseCurve, double start, Func<double, Point3d> unwound) : base(unwound, Joined(baseCurve.Domain, [start])) => (Base, Start) = (baseCurve, start);
        public Curve Base { get; }
        public double Start { get; }

        public static Fin<Involute> Validated(Tolerances tolerances, Curve baseCurve, double start)
            => (Conversions.Within(baseCurve.Domain, start),
             Smooth(CurveEvaluation.Kinks(tolerances, baseCurve, Continuity.G1_continuous)),
             ArcLengths.Of(baseCurve))
                .Apply((at, _, arcs) => arcs.At(at).Map(wound => new Involute(baseCurve, at, Unwound(baseCurve, arcs, wound)))).As().Bind(static involute => involute);

        private static Func<double, Point3d> Unwound(Curve baseCurve, ArcLengths arcs, double wound)
            => t => {
                (Point3d point, Vector3d tangent) = CurveEvaluation.Ray(baseCurve, t);
                return point - tangent * (arcs.At(t).ThrowIfFail() - wound);
            };
    }

    public sealed record Evolute : ParametricCurve {
        private Evolute(Curve baseCurve, Seq<double> joins) : base(t => Center(baseCurve.PointAt(t), baseCurve.CurvatureAt(t)), joins) => Base = baseCurve;
        public Curve Base { get; }

        public static Fin<Evolute> Validated(Tolerances tolerances, Curve baseCurve)
            => (new Spacing.Inflections().Found(tolerances, baseCurve).Bind(Smooth),
             Products.Each(toSeq(Enumerable.Range(0, baseCurve.SpanCount).Select(baseCurve.SpanDomain)), (span, index) => Bent(baseCurve, span, index)),
             new Spacing.CurvatureMaxima().Found(tolerances, baseCurve))
                .Apply((_, _, maxima) => new Evolute(baseCurve, Joined(baseCurve.Domain, maxima + CurveEvaluation.Kinks(tolerances, baseCurve, Continuity.G2_continuous)))).As();

        private static Fin<Unit> Bent(Curve curve, Interval span, int index)
            => CurveEvaluation.Measured(curve, span.T0, span.T1)
                .Bind(length => Fault.Unless(Seq(0.25, 0.5, 0.75).ForAll(at => curve.CurvatureAt(span.ParameterAt(at)).Length * length > RhinoMath.ZeroTolerance), RhinoReason.Invalid, span, index));

        private static Point3d Center(Point3d point, Vector3d curvature) => point + curvature / curvature.SquareLength;
    }

    private static Fin<Unit> Smooth(Seq<double> breaks) => Fault.Unless(breaks.IsEmpty, RhinoReason.Invalid, breaks.Count);

    private static Seq<double> Joined(Interval domain, Seq<double> interior) => Seq(domain.T0) + toSeq(interior.Filter(t => t > domain.T0 && t < domain.T1).Distinct().Order()) + Seq(domain.T1);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurveLowerings {

    // --- [CLOSED_FORMS]

    extension(AnalyticCurve curve) {
        public IO<NurbsCurve> ToNurbs(Plane frame, Tolerances tolerances) => Traced(t => curve.At(t).ToPoint3d(frame), curve.Joins, tolerances);
    }

    extension(RationalQuadratic conic) {
        public IO<NurbsCurve> ToNurbs(Plane frame)
            => Nurbs(() => new BezierCurve([new Point4d(conic.Start.ToPoint3d(frame)), new Point4d(conic.Apex.ToPoint3d(frame)) * conic.Weight, new Point4d(conic.End.ToPoint3d(frame))]));
    }

    extension(HermiteSpline spline) {
        public IO<NurbsCurve> ToNurbs(Plane frame)
            => (from curve in Products.Acquired(Products.Of(() => NurbsCurve.Create(periodic: false, degree: 3,
                    spline.Spans.Bind(static span => Seq(span.Start, span.StartControl, span.EndControl)).Add(spline.Spans[^1].End).Map(control => control.ToPoint3d(frame)))))
                from knotted in IO.lift(() => toSeq(Enumerable.Range(0, curve.Knots.Count)).Iter(knot => curve.Knots[knot] = knot / 3))
                select curve).BracketFail();
    }

    extension(Ellipse ellipse) {
        public IO<NurbsCurve> ToNurbs(Interval angles)
            => (from circle in Products.Acquired(Products.Of(() => NurbsCurve.CreateFromArc(new Arc(new Circle(ellipse.Plane, 1d), angles))))
                from scaled in Products.Accepted(() => circle.Transform(Transform.Scale(ellipse.Plane, ellipse.Radius1, ellipse.Radius2, 1d)))
                select circle).BracketFail();
    }

    // --- [CONVERSIONS]

    internal static IO<Seq<NurbsCurve>> Nurbs(Seq<Curve> curves) => Products.Many(() => curves.Map(static curve => curve.ToNurbsCurve()));

    private static IO<NurbsCurve> Nurbs(Func<BezierCurve> create) => use(create).Bind(static bezier => Products.Of(bezier.ToNurbsCurve)).Bracket();

    // --- [TRACING]

    private const int Samples = 32;

    internal static IO<NurbsCurve> Traced(Func<double, Point3d> point, Seq<double> joins, Tolerances tolerances)
        => Products.Acquired(Products.Transfer(joins.Zip(joins.Tail, (start, end) => Piece(point, new Interval(start, end), tolerances))))
            .Bind(static pieces => Edits.Apply(Stage.Geometry<NurbsCurve>(), pieces[0], [Step.Of<NurbsCurve>(held => pieces.Tail.ForAll(held.Append))])).Bracket();

    private static IO<NurbsCurve> Piece(Func<double, Point3d> point, Interval domain, Tolerances tolerances)
        => (from reach in IO.lift(() => Reach(point, domain))
            from line in Products.Acquired(Products.Of(() => NurbsCurve.CreateFromLine(new Line(Point3d.Origin, Vector3d.XAxis, reach))))
            from traced in Morphs.Morph(tolerances, Seq(line), new MorphKind.Point(at => point(domain.ParameterAt(at.X / reach))), preserveStructure: false, quickPreview: false)
            from spanned in IO.lift(() => traced[0].Domain = domain)
            select traced[0]).Bracket();

    internal static Fin<double> Reach(Func<double, Point3d> point, Interval domain) {
        double reach = new Polyline(Enumerable.Range(0, Samples + 1).Select(sample => point(domain.ParameterAt((double)sample / Samples)))).Length;
        return Fault.Unless(reach is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, domain).Map(_ => reach);
    }
}
