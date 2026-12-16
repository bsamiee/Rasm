using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CurveMeasure {
    public static readonly CurveMeasure Parameter = new(static (curve, t) => Conversions.Within(curve.Domain, t));
    public static readonly CurveMeasure Length = new(static (curve, length) => Fault.Unless(curve.LengthParameter(length, out double t), RhinoReason.OutOfRange, length).Map(_ => t));
    public static readonly CurveMeasure NormalizedLength = new(static (curve, fraction) =>
        fraction is >= 0d and <= 1d && curve.NormalizedLengthParameter(fraction, out double t)
            ? t
            : Fault.Of(RhinoReason.OutOfRange, fraction));
    public static readonly CurveMeasure NurbsForm = new(static (curve, parameter) =>
        Fault.Unless(curve.GetCurveParameterFromNurbsFormParameter(parameter, out double t), RhinoReason.OutOfRange, parameter).Map(_ => t));

    [UseDelegateFromConstructor]
    internal partial Fin<double> Resolve(Curve curve, double value);
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveAddress {
    public sealed record Along(CurveMeasure Measure, double Value) : CurveAddress;

    public sealed record OnSegment(int Segment, double T) : CurveAddress;

    public sealed record Nearest(Point3d To) : CurveAddress;
}

public sealed record CurvePoint(
    double Parameter, Point3d Point, Vector3d Tangent, Vector3d Curvature, double Torsion,
    Vector3d Jerk, Vector3d Yank, Seq<Vector3d> Derivatives);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurvePoints {
    extension(Curve curve) {
        public Fin<double> Parameter(CurveAddress at)
            => at switch {
                CurveAddress.Along { Measure: var measure, Value: var value } => measure.Resolve(curve, value),
                CurveAddress.OnSegment { Segment: var segment, T: var t } =>
                    from held in curve.Within(ComponentIndexType.PolycurveSegment, Seq(segment))
                    from polycurve in Conversions.Cast<PolyCurve>(curve)
                    from piece in Conversions.Required(polycurve.SegmentCurve(segment), segment)
                    from local in Conversions.Within(piece.Domain, t)
                    from global in Conversions.Required(Conversions.Present(polycurve.PolyCurveParameter(segment, local)))
                    select global,
                CurveAddress.Nearest { To: var to } => Fault.Unless(curve.ClosestPoint(to, out double t), RhinoReason.Declined, to).Map(_ => t),
            };

        public Fin<double> LengthAt(CurveAddress at) => curve.Parameter(at).Bind(t => Spacing.Measured(curve, curve.Domain.T0, t));

        public Fin<CurvePoint> At(CurveAddress at, int order = 2, CurveEvaluationSide side = CurveEvaluationSide.Default)
            => from t in curve.Parameter(at)
               from jet in Conversions.Required(curve.DerivativeAt(t, order, side))
               select new CurvePoint(
                   t, new Point3d(jet[0]), curve.TangentAt(t), curve.CurvatureAt(t), curve.TorsionAt(t),
                   curve.JerkAt(t), curve.YankAt(t), toSeq(jet.Skip(1)).Strict());
    }
}
