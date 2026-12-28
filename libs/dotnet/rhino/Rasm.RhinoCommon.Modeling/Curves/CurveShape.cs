using System.Runtime.CompilerServices;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CurveShape(
    Line, Polyline, Circle, Arc, Ellipse, Rectangle3d, ArcChain, ParametricCurve, CurveShape.EllipticArc, CurveShape.Parabola, CurveShape.Hyperbola) {
    public sealed record EllipticArc(Ellipse Ellipse, Interval Angles);

    public sealed record Parabola(Point3d Focus, Point3d Start, Point3d End);

    public sealed record Hyperbola(Point3d Focus1, Point3d Focus2, Point3d Start, Point3d End) {
        internal Fin<ParametricCurve> Spline {
            get {
                Point3d center = Focus1 + 0.5d * (Focus2 - Focus1);
                (double first, double second) = (Start.DistanceTo(Focus1), Start.DistanceTo(Focus2));
                Vector3d focal = (first < second ? Focus1 : Focus2) - center;
                double transverse = 0.5d * double.Abs(first - second);
                double conjugate = double.Sqrt((focal.Length - transverse) * (focal.Length + transverse));
                Vector3d along = focal / focal.Length;
                Vector3d rise = End - Start - (End - Start) * along * along;
                Vector3d across = rise / rise.Length;
                double Turned(Point3d at) => double.Asinh((at - center) * across / conjugate);
                return (from span in ParameterSpan.Validated(Turned(Start), Turned(End))
                        from arc in ParametricCurve.Spline.Hyperbola(center.ToVector3D(), (transverse * along).ToVector3D(), (conjugate * across).ToVector3D(), span)
                        select (ParametricCurve)arc).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, this));
            }
        }
    }

    // --- [READING]

    public static Fin<CurveShape> Of(Tolerances tolerances, Curve curve, Option<Plane> frame = default) {
        using Curve? local = curve.DuplicateCurve();
        return from held in Conversions.Required(local)
               from placed in Fault.Unless(held.Transform(Transform.PlaneToPlane(frame.IfNone(Plane.WorldXY), Plane.WorldXY)), RhinoReason.Declined, frame)
               from shape in Recognized(tolerances, held).Match(Some: static closed => Fin.Succ(closed), None: () => held.ToParametric(tolerances.Absolute).Map(static CurveShape (exact) => exact))
               select shape;
    }

    private static Option<CurveShape> Recognized(Tolerances tolerances, Curve curve) {
        double tolerance = tolerances.Absolute;
        return curve switch {
            _ when curve.IsShort(tolerance) => None,
            _ when curve.IsLinear(tolerance) => Some<CurveShape>(new Line(curve.PointAtStart, curve.PointAtEnd)),
            _ when curve.TryGetPolyline(out Polyline polygon) => Some<CurveShape>(polygon),
            _ when curve.TryGetCircle(out Circle circle, tolerance) => Some<CurveShape>(circle),
            _ when curve.TryGetArc(out Arc arc, tolerance) => Some<CurveShape>(arc),
            _ when curve.TryGetEllipse(out Ellipse ellipse, tolerance) => Some<CurveShape>(curve.IsClosed ? ellipse : Swept(curve, ellipse)),
            _ => curve.GetConicSectionType(out Point3d first, out Point3d second, out _) switch {
                ConicSectionType.Parabola => Some<CurveShape>(new Parabola(first, curve.PointAtStart, curve.PointAtEnd)),
                ConicSectionType.Hyperbola => Some<CurveShape>(new Hyperbola(first, second, curve.PointAtStart, curve.PointAtEnd)),
                ConicSectionType.Unknown or ConicSectionType.Circle or ConicSectionType.Ellipse => Chained(tolerances, curve),
            },
        };
    }

    private static CurveShape Swept(Curve curve, Ellipse ellipse) {
        double start = Angle(curve.PointAtStart);
        double sweep = Turned(curve.PointAtEnd);
        return Turned(curve.PointAt(curve.Domain.Mid)) < sweep
            ? new EllipticArc(ellipse, new Interval(start, start + sweep))
            : new EllipticArc(new Ellipse(new Plane(ellipse.Center, ellipse.Plane.XAxis, -ellipse.Plane.YAxis), ellipse.Radius1, ellipse.Radius2),
                new Interval(-start, double.Tau - start - sweep));

        double Angle(Point3d at) => double.Atan2((at - ellipse.Center) * ellipse.Plane.YAxis / ellipse.Radius2, (at - ellipse.Center) * ellipse.Plane.XAxis / ellipse.Radius1);

        double Turned(Point3d at) => Euclid.Modulus(Angle(at) - start, double.Tau);
    }

    private static Option<CurveShape> Chained(Tolerances tolerances, Curve curve) {
        using Curve? parted = curve.Simplify(CurveSimplifyOptions.SplitAtFullyMultipleKnots | CurveSimplifyOptions.RebuildArcs, tolerances.Absolute, tolerances.Angle);
        return from arcs in Struck(parted ?? curve)
               from chain in ArcChain.Validated(arcs, tolerances.Absolute).ToOption()
               select (CurveShape)chain;

        Option<Seq<CircularArc>> Struck(Curve piece)
            => piece is PolyCurve whole
                ? toSeq(Enumerable.Range(0, whole.SegmentCount)).Traverse(at => Optional(whole.SegmentCurve(at)).Bind(Struck)).As().Map(static parts => parts.Flatten().Strict())
                : piece.IsLinear(tolerances.Absolute) ? Some(Seq(Flat(piece.PointAtStart, piece.PointAtEnd)))
                : piece.TryGetPolyline(out Polyline sides) ? Some(toSeq(sides.GetSegments()).Map(static side => Flat(side.From, side.To)).Strict())
                : piece.TryGetArc(Plane.WorldXY, out Arc arc, tolerances.Absolute) && piece.PointAt(piece.Domain.Mid) is var middle
                    ? Some(Seq(new CircularArc(arc.Center.ToComplex(Plane.WorldXY), piece.PointAtStart.ToComplex(Plane.WorldXY),
                        double.CopySign(arc.Angle, Vector3d.CrossProduct(middle - piece.PointAtStart, piece.PointAtEnd - middle).Z))))
                    : None;

        static CircularArc Flat(Point3d first, Point3d last) {
            const double Reach = 1e7d;
            (System.Numerics.Complex start, System.Numerics.Complex end) = (first.ToComplex(Plane.WorldXY), last.ToComplex(Plane.WorldXY));
            return new(start + (end - start) * new System.Numerics.Complex(0.5d, -Reach), start, -2d * double.Atan(0.5d / Reach));
        }
    }

    // --- [DRAWING]

    internal IO<Curve> Drawn(Conditions conditions, Transform place)
        => this switch {
            Line line => Moved(place, () => new LineCurve(line)),
            Polyline polygon => Moved(place, () => new PolylineCurve(polygon)),
            Rectangle3d rectangle => Moved(place, () => new PolylineCurve(rectangle.ToPolyline())),
            Circle circle => Moved(place, () => new ArcCurve(circle)),
            Arc arc => Moved(place, () => new ArcCurve(arc)),
            Ellipse ellipse => Moved(place, () => NurbsCurve.CreateFromEllipse(ellipse)),
            EllipticArc { Ellipse: var ellipse, Angles: var angles } => Moved(place * Transform.Scale(ellipse.Plane, ellipse.Radius1, ellipse.Radius2, 1d),
                () => NurbsCurve.CreateFromArc(new Arc(new Circle(ellipse.Plane, 1d), angles))),
            Parabola { Focus: var focus, Start: var start, End: var end } => Moved(place, () => NurbsCurve.CreateParabolaFromFocus(focus, start, end)),
            Hyperbola hyperbola => IO.lift(hyperbola.Spline).Bind(spline => Drawn(conditions, spline, place)),
            ArcChain { Arcs: var arcs } => Placed(place, CurveCombination.Appended(arcs.Map(arc => Calls.Of<Curve>(() => Piece(arc, place, conditions.Tolerances.Absolute))))),
            ParametricCurve curve => Drawn(conditions, curve, place),
            null => IO.fail<Curve>(Fault.Of(RhinoReason.Missing, nameof(CurveShape))),
        };

    private static IO<Curve> Drawn(Conditions conditions, ParametricCurve curve, Transform place)
        => curve switch {
            ParametricCurve.Spline { Net: var net } => Moved(place, () => Lowered(net)),
            ParametricCurve.Transformed { Curve: var inner, Map: var map } => IO.lift(map.ToTransform()).Bind(moved => Drawn(conditions, inner, place * moved)),
            ParametricCurve.Joined { Pieces: var pieces } => CurveCombination.Appended(pieces.Map(piece => Drawn(conditions, piece, place))).Map(whole => Spanned(whole, curve.Domain)),
            ParametricCurve.Trimmed { Curve: var whole, Reversed: var reversed } => Scopes.Acquired(Drawn(conditions, whole, place)).Bind(drawn =>
                Scopes.Transfer(Calls.Of(() => drawn.Trim(curve.Domain.ToInterval())), piece =>
                    when(reversed, Calls.Accepted(piece.Reverse)).As().Map(_ => Spanned(piece, curve.Domain)))).Bracket(),
            ParametricCurve.Harmonic or ParametricCurve.Trochoid or ParametricCurve.Superformula or ParametricCurve.Intrinsic or ParametricCurve.Function or ParametricCurve.Offset
                => CurveForm.Traced(conditions, t => place * curve.At(t).ToPoint3d(), curve.Joins).Map(static Curve (traced) => traced),
        };

    private static Curve Piece(CircularArc arc, Transform place, double tolerance) {
        System.Numerics.Complex rise = arc.At(0.5d) - (arc.Start + arc.End) / 2d;
        return (place * new Vector3d(rise.Real, rise.Imaginary, 0d)).Length <= tolerance
            ? new LineCurve(arc.Start.Raised.ToPoint3d(), arc.End.Raised.ToPoint3d())
            : new ArcCurve(Turned(arc));
    }

    private static Arc Turned(CircularArc arc) {
        double turn = double.CopySign(1d, arc.Sweep);
        double start = turn * (arc.Start - arc.Center).Phase;
        return new Arc(new Circle(new Plane(new Point3d(arc.Center.Real, arc.Center.Imaginary, 0d), Vector3d.XAxis, turn * Vector3d.YAxis), arc.Radius),
            new Interval(start, start + double.Abs(arc.Sweep)));
    }

    private static NurbsCurve Lowered(ControlNet net) {
        KnotVector axis = net.Axes[0];
        NurbsCurve curve = new(dimension: 3, net.IsRational, axis.Degree + 1, axis.Count);
        axis.HostKnots.ForEach((knot, index) => curve.Knots[index] = knot);
        net.Controls.ForEach((control, index) => curve.Points.SetPoint(index, control.ToPoint4d()));
        return curve;
    }

    private static Curve Spanned(Curve curve, ParameterSpan domain) {
        curve.Domain = domain.ToInterval();
        return curve;
    }

    private static IO<Curve> Moved(Transform place, Func<Curve?> make, [CallerArgumentExpression(nameof(make))] string expression = "") => Placed(place, Calls.Of(make, expression));

    private static IO<Curve> Placed(Transform place, IO<Curve> made) => Scopes.Transfer(made, curve => Calls.Accepted(() => curve.Transform(place)).Map(_ => curve));
}
