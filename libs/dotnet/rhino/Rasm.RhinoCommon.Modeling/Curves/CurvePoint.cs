using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CurveMeasure {
    public static readonly CurveMeasure Parameter = new(
        static (curve, t) => Conversions.Within(curve.Domain, t),
        static (_, _, stations) => stations.Map(static t => (t, t)).Strict());

    public static readonly CurveMeasure NormalizedParameter = new(
        static (curve, fraction) => Conversions.Within(new Interval(0d, 1d), fraction).Map(curve.Domain.ParameterAt),
        static (_, span, stations) => stations.Map(t => (t, span.NormalizedParameterAt(t))).Strict());

    public static readonly CurveMeasure Length = new(
        static (curve, length) => length is >= 0d and < double.PositiveInfinity && curve.LengthParameter(length, out double t)
            ? t : Fault.Of(RhinoReason.OutOfRange, length),
        static (curve, span, stations) => Spacing.Reached(curve, stations, span.T0));

    public static readonly CurveMeasure NormalizedLength = new(
        static (curve, fraction) => fraction is >= 0d and <= 1d && curve.NormalizedLengthParameter(fraction, out double t)
            ? t : Fault.Of(RhinoReason.OutOfRange, fraction),
        Spacing.Normalized);

    public static readonly CurveMeasure NurbsForm = new(
        static (curve, parameter) => curve.GetCurveParameterFromNurbsFormParameter(parameter, out double t)
            ? t : Fault.Of(RhinoReason.OutOfRange, parameter),
        static (curve, _, stations) => Calls.Each(stations, (t, index) =>
            Fault.Unless(curve.GetNurbsFormParameterFromCurveParameter(t, out double at), RhinoReason.Declined, t, index).Map(_ => (t, at))));

    [UseDelegateFromConstructor]
    internal partial Fin<double> Resolve(Curve curve, double value);

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<(double Parameter, double Coordinate)>> Read(Curve curve, Interval span, Seq<double> stations);
}

public readonly union CurveAddress((CurveMeasure Measure, double Value), (int Segment, double Parameter), Point3d, (Point3d To, double Within));

public sealed record CurvePoint(
    double Parameter, Point3d Point, CurveEvaluationSide Side, Seq<Vector3d> Derivatives,
    Option<Vector3d> Tangent = default, Option<Vector3d> Curvature = default, Option<double> Torsion = default,
    Option<Vector3d> Jerk = default, Option<Vector3d> Yank = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurvePoints {
    extension(Curve curve) {
        internal IO<NurbsCurve> Nurbs => curve is NurbsCurve nurbs ? IO.pure(nurbs) : Scopes.Acquired(Calls.Of(curve.ToNurbsCurve));

        internal Fin<Interval> Subdomain(Option<Interval> requested) {
            Interval domain = curve.Domain;
            Interval span = requested.IfNone(domain);
            return span.IsIncreasing && domain.IncludesInterval(span)
                ? span
                : Fault.Of(RhinoReason.OutOfRange, (span, domain), curve is BrepEdge edge ? Some(edge.EdgeIndex) : None);
        }

        public Fin<double> Parameter(CurveAddress at)
            => at switch {
                ValueTuple<CurveMeasure, double>(var measure, var value) => measure.Resolve(curve, value),
                ValueTuple<int, double>(var segment, var t) when curve is PolyCurve polycurve =>
                    from held in polycurve.Within(ComponentIndexType.PolycurveSegment, [segment])
                    from piece in Conversions.Required(polycurve.SegmentCurve(segment), segment)
                    from local in Conversions.Within(piece.Domain, t)
                    from global in Conversions.Required(Conversions.Present(polycurve.PolyCurveParameter(segment, local)))
                    select global,
                ValueTuple<int, double> => Fault.Of(RhinoReason.Mismatched, curve.ObjectType),
                Point3d to => curve.Foot(to, None),
                ValueTuple<Point3d, double>(var to, var within) => curve.Foot(to, Some(within)),
                null => Fault.Of(RhinoReason.Missing, nameof(CurveAddress)),
            };

        private Fin<double> Foot(Point3d to, Option<double> within)
            => Closest.Foot(curve, to, within).Bind(found => found.Bind(static point => point.Parameters.Head).ToFin(Fault.Of(RhinoReason.Declined, to)));

        public Fin<double> LengthAt(CurveAddress at) => curve.Parameter(at).Bind(t => Spacing.Measured(curve, curve.Domain.T0, t));

        public Fin<CurvePoint> At(CurveAddress at, int order = 2, CurveEvaluationSide side = CurveEvaluationSide.Default)
            => from t in curve.Parameter(at)
               from supported in Fault.Unless(order >= 0 && order < System.Array.MaxLength, RhinoReason.OutOfRange, order)
               from direction in Conversions.Known(side)
               from jet in Conversions.Required(curve.DerivativeAt(t, order, direction))
               from complete in Fault.Unless(jet.Length - 1 == order, RhinoReason.Mismatched, (order, jet.Length))
               let sample = new CurvePoint(t, new Point3d(jet[0]), direction, toSeq(jet).Tail.Strict())
               from station in order is 0 ? sample : Native.Available ? Differentials(sample, jet) : Evaluated(curve, sample)
               select station;
    }

    private static unsafe Fin<CurvePoint> Differentials(CurvePoint sample, Vector3d[] jet)
        => Native.Value<rhino_curve_differentials>(sample.Parameter, result => {
            ReadOnlySpan<Vector3d> derivatives = jet.AsSpan(1, int.Min(4, jet.Length - 1));
            fixed (Vector3d* first = derivatives)
                return ModelingNative.rhino_curve_differentials_read(first, (nuint)derivatives.Length, result);
        }).Map(value => sample with {
            Tangent = Conversions.Present(value.defined.HasFlag(rhino_curve_differential_flags.tangent), value.tangent),
            Curvature = Conversions.Present(value.defined.HasFlag(rhino_curve_differential_flags.curvature), value.curvature),
            Torsion = Conversions.Present(value.defined.HasFlag(rhino_curve_differential_flags.torsion), value.torsion),
            Jerk = Conversions.Present(value.defined.HasFlag(rhino_curve_differential_flags.jerk), value.jerk),
            Yank = Conversions.Present(value.defined.HasFlag(rhino_curve_differential_flags.yank), value.yank),
        });

    private static Fin<CurvePoint> Evaluated(Curve curve, CurvePoint sample) {
        double t = sample.Parameter;
        Interval domain = curve.Domain;
        Seq<Vector3d> jet = sample.Derivatives;
        Vector3d tangent = jet[0];
        return !tangent.Unitize() ? sample
            : sample.Side is CurveEvaluationSide.Default || !domain.IncludesParameter(t, strict: true) ? Read(curve)
            : Conversions.Required(curve.Trim(sample.Side is CurveEvaluationSide.Below ? new Interval(domain.T0, t) : new Interval(t, domain.T1)))
                .Map(piece => { using (piece) return Read(piece); });

        CurvePoint Read(Curve source) => sample with {
            Tangent = Some(tangent),
            Curvature = jet.Count >= 2 ? Conversions.Present(source.CurvatureAt(t)) : None,
            Torsion = jet.Count >= 3 && !Vector3d.CrossProduct(jet[0], jet[1]).IsZero ? Conversions.Present(source.TorsionAt(t)) : None,
            Jerk = jet.Count >= 3 ? Conversions.Present(source.JerkAt(t)) : None,
            Yank = jet.Count >= 4 ? Conversions.Present(source.YankAt(t)) : None,
        };
    }
}
