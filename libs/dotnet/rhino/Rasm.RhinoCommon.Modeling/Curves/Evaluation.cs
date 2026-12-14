using Rasm.RhinoCommon.Document.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class AscendingParameters {
    public Seq<double> Values { get; }

    public static Fin<AscendingParameters> Validated(Seq<double> values)
        => (Fault.Unless(values.Count >= 2, RhinoReason.OutOfRange, values.Count), Products.Each(values.Zip(values.Tail), static (pair, index) => Fault.Unless(pair.First < pair.Second, RhinoReason.OutOfRange, pair, index)))
            .Apply((_, _) => new AscendingParameters(values)).As();
}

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

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record CurveAddress {
    public sealed record Along(CurveMeasure Measure, double Value) : CurveAddress;

    public sealed record OnSegment(int Segment, double T) : CurveAddress;
}

public readonly record struct CurveSample(double Parameter, Point3d Point) {
    internal static CurveSample Of(Curve curve, double parameter) => new(parameter, curve.PointAt(parameter));
}

public sealed record CurveJet(CurveSample At, Vector3d Tangent, Vector3d Curvature, double Torsion, Seq<Vector3d> Derivatives);

public sealed record CurveDeviation(double Distance, CurveSample OnA, CurveSample OnB);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurveEvaluation {

    // --- [ADDRESSES]

    public static Fin<double> Resolve(Curve curve, CurveAddress at)
        => at.Switch(
            curve,
            along: static (held, address) => address.Measure.Resolve(held, address.Value),
            onSegment: static (held, address) => held.Within(ComponentIndexType.PolycurveSegment, Seq(address.Segment)).Bind(_ => {
                PolyCurve polycurve = (PolyCurve)held;
                using Curve segment = polycurve.SegmentCurve(address.Segment);
                return Conversions.Within(segment.Domain, address.T)
                    .Bind(local => Conversions.Required(Conversions.Present(polycurve.PolyCurveParameter(address.Segment, local))));
            }));

    // --- [JETS]

    public static Fin<CurveJet> Jet(Curve curve, CurveAddress at, int order, CurveEvaluationSide side)
        => from t in Resolve(curve, at)
           from jet in Conversions.Required(curve.DerivativeAt(t, int.Max(order, 3), side))
           from tangent in Conversions.Required(Conversions.Present(Directed(curve, t, jet[1], jet[2])).Filter(static tangent => !tangent.IsTiny()))
           let binormal = Vector3d.CrossProduct(jet[1], jet[2])
           let bends = binormal.SquareLength > RhinoMath.Epsilon * jet[1].SquareLength * jet[2].SquareLength
           select new CurveJet(
               new CurveSample(t, new Point3d(jet[0])), tangent,
               bends ? Vector3d.CrossProduct(binormal, jet[1]) / (jet[1].SquareLength * jet[1].SquareLength) : Vector3d.Zero,
               bends ? binormal * jet[3] / binormal.SquareLength : 0d,
               toSeq(jet.Skip(1).Take(order).ToArray()));

    internal static (Point3d Point, Vector3d Tangent) Ray(Curve curve, double t)
        => curve.DerivativeAt(t, 2) is [var point, var velocity, var acceleration] ? (new Point3d(point), Directed(curve, t, velocity, acceleration)) : (curve.PointAt(t), curve.TangentAt(t));

    private static Vector3d Directed(Curve curve, double t, Vector3d velocity, Vector3d acceleration)
        => velocity.Length > RhinoMath.ZeroTolerance * acceleration.Length * curve.Domain.Length ? velocity / velocity.Length : curve.TangentAt(t);

    // --- [LENGTHS]

    public static Fin<double> LengthAt(Curve curve, CurveAddress at)
        => Resolve(curve, at).Bind(t => Measured(curve, curve.Domain.T0, t));

    internal static Fin<double> Measured(Curve curve, double start, double end)
        => curve.GetLength(new Interval(start, end)) is > 0d and var length
            ? length
            : Fault.Unless(curve.PointAt(start) == curve.PointAt(end), RhinoReason.Declined, (start, end)).Map(static _ => 0d);

    internal static Fin<Seq<(double Parameter, double Length)>> Reached(Curve curve, Seq<double> ascending)
        => Products.Each(curve.Domain.T0.Cons(ascending).Zip(ascending), (panel, _) =>
                Measured(curve, panel.First, panel.Second).Map(length => (Parameter: panel.Second, Length: length)))
            .Map(panels => panels.Scan((Parameter: curve.Domain.T0, Length: 0d), static (held, panel) => (panel.Parameter, held.Length + panel.Length)).Tail.Strict());

    // --- [SCANS]

    internal static Seq<double> Kinks(Tolerances tolerances, Curve curve, Continuity kind)
        => Breaks(tolerances, kind, curve.IsClosed, curve.Domain, (read, t0, t1, cosAngleTolerance, curvatureTolerance) =>
            Conversions.Present(curve.GetNextDiscontinuity(read, t0, t1, cosAngleTolerance, curvatureTolerance, out double t), t));

    internal static Seq<double> Breaks(Tolerances tolerances, Continuity kind, bool closed, Interval domain, Func<Continuity, double, double, double, double, Option<double>> next) {
        double cosAngle = Math.Cos(tolerances.Angle);
        Continuity read = closed ? kind switch {
            Continuity.C0_continuous => Continuity.C0_locus_continuous,
            Continuity.C1_continuous => Continuity.C1_locus_continuous,
            Continuity.C2_continuous => Continuity.C2_locus_continuous,
            Continuity.G1_continuous => Continuity.G1_locus_continuous,
            Continuity.G2_continuous => Continuity.G2_locus_continuous,
            _ => kind,
        } : kind;
        return toSeq(LanguageExt.List.unfold(domain.T0, t0 => t0 < domain.T1 ? next(read, t0, domain.T1, cosAngle, RhinoMath.SqrtEpsilon).Map(static t => (t, t)) : None)).Strict();
    }

    // --- [DEVIATION]

    public static Fin<(CurveDeviation Maximum, CurveDeviation Minimum)> Deviation(Tolerances tolerances, Curve curveA, Curve curveB)
        => Fault.Unless(
                Curve.GetDistancesBetweenCurves(curveA, curveB, tolerances.Absolute, out double maximum, out double maximumA, out double maximumB, out double minimum, out double minimumA, out double minimumB),
                RhinoReason.Declined, tolerances.Absolute)
            .Map(_ => (
                Maximum: new CurveDeviation(maximum, CurveSample.Of(curveA, maximumA), CurveSample.Of(curveB, maximumB)),
                Minimum: new CurveDeviation(minimum, CurveSample.Of(curveA, minimumA), CurveSample.Of(curveB, minimumB))));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ArcLengths {
    private const int LeastPanels = 64;
    private readonly Curve _curve;
    private readonly ImmutableArray<double> _parameters;
    private readonly ImmutableArray<double> _lengths;

    private ArcLengths(Curve curve, Seq<(double Parameter, double Length)> reached)
        => (_curve, _parameters, _lengths) = (curve, [.. reached.Map(static anchor => anchor.Parameter)], [.. reached.Map(static anchor => anchor.Length)]);

    internal double Total => _lengths[^1];

    internal static Fin<ArcLengths> Of(Curve curve) {
        int panels = int.Max(LeastPanels / curve.SpanCount, 1);
        return from reached in CurveEvaluation.Reached(curve, toSeq(Enumerable.Range(0, curve.SpanCount).Select(curve.SpanDomain)
                   .SelectMany(span => Enumerable.Range(0, panels).Select(panel => span.ParameterAt((double)panel / panels)))).Add(curve.Domain.T1))
               from extended in Fault.Unless(reached[^1].Length > 0d, RhinoReason.Invalid, curve.Domain)
               select new ArcLengths(curve, reached);
    }

    internal Fin<double> At(double t) {
        int panel = Below(_parameters.AsSpan(), t);
        return CurveEvaluation.Measured(_curve, _parameters[panel], t).Map(length => _lengths[panel] + length);
    }

    internal Fin<double> Parameter(double length) {
        int panel = Below(_lengths.AsSpan(), length);
        (double start, double end) = (_lengths[panel], _lengths[panel + 1]);
        return end > start
            ? Fault.Unless(_curve.NormalizedLengthParameter(double.Clamp((length - start) / (end - start), 0d, 1d), out double t, new Interval(_parameters[panel], _parameters[panel + 1])), RhinoReason.Declined, length)
                .Map(_ => t)
            : _parameters[panel];
    }

    private static int Below(ReadOnlySpan<double> anchors, double value)
        => int.Clamp(anchors.BinarySearch(value) switch { >= 0 and var found => found, var next => ~next - 1 }, 0, anchors.Length - 2);
}
