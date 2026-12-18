using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CurveMeasure {
    public static readonly CurveMeasure Parameter = new(static (curve, t) => Conversions.Within(curve.Domain, t));
    public static readonly CurveMeasure Length = new(static (curve, length) =>
        length is >= 0d and < double.PositiveInfinity && curve.LengthParameter(length, out double t)
            ? t
            : Fault.Of(RhinoReason.OutOfRange, length));
    public static readonly CurveMeasure NormalizedLength = new(static (curve, fraction) =>
        fraction is >= 0d and <= 1d && curve.NormalizedLengthParameter(fraction, out double t)
            ? t
            : Fault.Of(RhinoReason.OutOfRange, fraction));
    public static readonly CurveMeasure NurbsForm = new(static (curve, parameter) =>
        curve.GetCurveParameterFromNurbsFormParameter(parameter, out double t)
            ? t
            : Fault.Of(RhinoReason.OutOfRange, parameter));

    [UseDelegateFromConstructor]
    internal partial Fin<double> Resolve(Curve curve, double value);
}

public closed record CurveAddress {
    public sealed record Along(CurveMeasure Measure, double Value) : CurveAddress;

    public sealed record OnSegment(int Segment, double T) : CurveAddress;

    public sealed record Nearest(Point3d To) : CurveAddress {
        public Option<double> MaximumDistance { get; init; }
    }
}

public sealed record CurvePoint(
    double Parameter, Point3d Point, Vector3d Tangent, Vector3d Curvature, double Torsion,
    Vector3d Jerk, Vector3d Yank, Seq<Vector3d> Derivatives);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurvePoints {
    extension(Curve curve) {
        internal IO<NurbsCurve> Nurbs => curve is NurbsCurve nurbs ? IO.pure(nurbs) : Scopes.Acquired(Calls.Of(curve.ToNurbsCurve));

        public Fin<double> Parameter(CurveAddress at)
            => at switch {
                CurveAddress.Along { Measure: var measure, Value: var value } => measure.Resolve(curve, value),
                CurveAddress.OnSegment { Segment: var segment, T: var t } when curve is PolyCurve polycurve =>
                    from held in polycurve.Within(ComponentIndexType.PolycurveSegment, [segment])
                    from piece in Conversions.Required(polycurve.SegmentCurve(segment), segment)
                    from local in Conversions.Within(piece.Domain, t)
                    from global in Conversions.Required(Conversions.Present(polycurve.PolyCurveParameter(segment, local)))
                    select global,
                CurveAddress.OnSegment => Fault.Of(RhinoReason.Mismatched, curve.ObjectType),
                CurveAddress.Nearest nearest =>
                    from valid in Fault.Unless(nearest.To.IsValid, RhinoReason.Invalid, nearest.To)
                    from bounded in Fault.Unless(nearest.MaximumDistance.ForAll(static distance => distance is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, nearest)
                    from found in Fault.Unless(curve.ClosestPoint(nearest.To, out double t, nearest.MaximumDistance.IfNone(0d)), RhinoReason.Declined, nearest.To).Map(_ => t)
                    select found,
            };

        public Fin<double> LengthAt(CurveAddress at) => curve.Parameter(at).Bind(t => Spacing.Measured(curve, curve.Domain.T0, t));

        public Fin<CurvePoint> At(CurveAddress at, int order = 2, CurveEvaluationSide side = CurveEvaluationSide.Default)
            => from t in curve.Parameter(at)
               from supported in Fault.Unless(order >= 0, RhinoReason.OutOfRange, order)
               from direction in Conversions.Known(side)
               let domain = curve.Domain
               from station in (direction switch {
                   CurveEvaluationSide.Below when t > domain.T0 => Some(new Interval(domain.T0, t)),
                   CurveEvaluationSide.Above when t < domain.T1 => Some(new Interval(t, domain.T1)),
                   _ => Option<Interval>.None,
               }).Match(
                   Some: span => Conversions.Required(curve.Trim(span)).Bind(piece => {
                       using (piece) return Evaluated(piece, t, order, direction);
                   }),
                   None: () => Evaluated(curve, t, order, direction))
               select station;
    }

    private static Fin<CurvePoint> Evaluated(Curve curve, double t, int order, CurveEvaluationSide side)
        => from jet in Conversions.Required(curve.DerivativeAt(t, order, side))
           from complete in Fault.Unless(jet.Length - 1 == order, RhinoReason.Mismatched, (order, jet.Length))
           select new CurvePoint(
               t, new Point3d(jet[0]), curve.TangentAt(t), curve.CurvatureAt(t), curve.TorsionAt(t),
               curve.JerkAt(t), curve.YankAt(t), toSeq(jet).Tail.Strict());
}
