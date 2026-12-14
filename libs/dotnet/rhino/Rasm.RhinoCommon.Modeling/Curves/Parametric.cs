using Rasm.Geometry;
using Rasm.RhinoCommon.Document.Units;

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
        private Involute(Curve baseCurve, double start) : base(Unwound(baseCurve, start), Joined(baseCurve.Domain, [start])) => (Base, Start) = (baseCurve, start);
        public Curve Base { get; }
        public double Start { get; }

        public static Fin<Involute> Validated(Tolerances tolerances, Curve baseCurve, double start)
            => (Conversions.Within(baseCurve.Domain, start),
             Smooth(CurveEvaluation.Kinks(tolerances, baseCurve, Continuity.G1_continuous)))
                .Apply((at, _) => new Involute(baseCurve, at)).As();

        private static Func<double, Point3d> Unwound(Curve baseCurve, double start) {
            ArcLengths arcs = new(baseCurve);
            double wound = arcs.At(start);
            return t => {
                (Point3d point, Vector3d tangent) = CurveEvaluation.Ray(baseCurve, t);
                return point - (tangent * (arcs.At(t) - wound));
            };
        }
    }

    public sealed record Evolute : ParametricCurve {
        private Evolute(Curve baseCurve, Seq<double> joins) : base(t => Center(baseCurve.PointAt(t), baseCurve.CurvatureAt(t)), joins) => Base = baseCurve;
        public Curve Base { get; }

        public static Fin<Evolute> Validated(Tolerances tolerances, Curve baseCurve)
            => (new Spacing.Inflections().Found(tolerances, baseCurve).Bind(Smooth), new Spacing.CurvatureMaxima().Found(tolerances, baseCurve))
                .Apply((_, maxima) => new Evolute(baseCurve, Joined(baseCurve.Domain, maxima + CurveEvaluation.Kinks(tolerances, baseCurve, Continuity.G2_continuous)))).As();

        private static Point3d Center(Point3d point, Vector3d curvature) => curvature.SquareLength > 0d ? point + (curvature / curvature.SquareLength) : Point3d.Unset;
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

    internal static IO<NurbsCurve> Traced(Func<double, Point3d> point, Seq<double> joins, Tolerances tolerances)
        => (from lines in Products.Acquired(Products.Many(() => joins.Zip(joins.Tail, static (start, end) => NurbsCurve.CreateFromLine(new Line(start, 0d, 0d, end, 0d, 0d)))))
            from pieces in Products.Acquired(Morphs.Morph(tolerances, lines, new MorphKind.Point(at => point(at.X)), preserveStructure: false, quickPreview: false))
            from whole in Edits.Apply(Stage.Geometry<NurbsCurve>(), pieces[0], [Step.Of<NurbsCurve>(held => pieces.Tail.ForAll(held.Append))])
            select whole).Bracket();
}
