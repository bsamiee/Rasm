using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.Integration;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ParameterSpan {
    public double Start { get; }
    public double End { get; }
    public double Length => End - Start;

    public static Fin<ParameterSpan> Validated(double start, double end)
        => (Fault.Unless(double.IsFinite(start) && double.IsFinite(end) && double.IsFinite(end - start), GeometryReason.Range, (start, end)),
         Fault.Unless(start < end, GeometryReason.Order, (start, end)))
            .Apply((_, _) => new ParameterSpan(start, end)).As();
}

[SmartEnum]
public sealed partial class RollSide {
    public static readonly RollSide Outside = new(1);
    public static readonly RollSide Inside = new(-1);

    public int Sign { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Roll {
    public sealed record Line(int Arches) : Roll;
    public sealed record Circle(int Fixed, int Rolling, RollSide Side) : Roll {
        internal double Speed => (Fixed + ((double)Side.Sign * Rolling)) / Rolling;
    }
}

public readonly record struct HarmonicTerm(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine) {
    internal bool IsFinite => Cosine.IsFinite && Sine.IsFinite;
    internal bool IsMoving => Frequency > 0 && IsFinite && (Cosine.IsNonZero || Sine.IsNonZero);

    internal Vector3D<double> At(double t) {
        (double sin, double cos) = double.SinCos(Frequency * t);
        return (cos * Cosine) + (sin * Sine);
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record AnalyticCurve {
    private AnalyticCurve(Seq<double> joins) => Joins = joins;
    public Seq<double> Joins { get; }
    public abstract Vector3D<double> At(double t);

    public sealed record Trochoid : AnalyticCurve {
        private Trochoid(Roll roll, double rollingRadius, double arm, Seq<double> joins) : base(joins) => (Roll, RollingRadius, Arm) = (roll, rollingRadius, arm);
        public Roll Roll { get; }
        public double RollingRadius { get; }
        public double Arm { get; }

        public override Vector3D<double> At(double t)
            => Planar(Roll.Switch(
                (Radius: RollingRadius, Arm, Turn: t),
                line: static (pen, _) => new Complex(pen.Radius * pen.Turn, pen.Radius) - (pen.Arm * new Complex(double.Sin(pen.Turn), double.Cos(pen.Turn))),
                circle: static (pen, circle) => Complex.FromPolarCoordinates(pen.Radius * circle.Speed, pen.Turn) - Complex.FromPolarCoordinates(circle.Side.Sign * pen.Arm, circle.Side.Sign * circle.Speed * pen.Turn)));

        public static Fin<Trochoid> Validated(Roll roll, double rollingRadius, double arm)
            => (Fault.Unless(double.IsFinite(rollingRadius) && rollingRadius > 0d && double.IsFinite(arm) && arm >= 0d, GeometryReason.Range, (rollingRadius, arm)), roll.Switch(
                line: static line => Fault.Unless(line.Arches is >= 1 and < int.MaxValue, GeometryReason.Count, line.Arches).Map(_ => toSeq(Generate.LinearSpaced(line.Arches + 1, 0d, double.Tau * line.Arches))),
                circle: static circle =>
                    from valid in (Fault.Unless(circle.Fixed >= 1 && circle.Rolling >= 1, GeometryReason.Count, (circle.Fixed, circle.Rolling)),
                         Fault.Unless(circle.Side == RollSide.Outside || (circle.Fixed != circle.Rolling && circle.Fixed != 2L * circle.Rolling), GeometryReason.Degenerate, (circle.Side, circle.Fixed, circle.Rolling)))
                            .Apply(static (_, _) => unit).As()
                    let gcd = Euclid.GreatestCommonDivisor(circle.Fixed, circle.Rolling)
                    let petals = circle.Fixed / gcd
                    from count in Fault.Unless(petals < int.MaxValue, GeometryReason.Count, (circle.Fixed, circle.Rolling))
                    select toSeq(Generate.LinearSpaced((int)petals + 1, 0d, double.Tau * circle.Rolling / gcd))))
                .Apply((_, joins) => new Trochoid(roll, rollingRadius, arm, joins)).As();
    }

    public sealed record Harmonic : AnalyticCurve {
        private Harmonic(Seq<HarmonicTerm> terms, Seq<double> joins) : base(joins) => Terms = terms;
        public Seq<HarmonicTerm> Terms { get; }
        public override Vector3D<double> At(double t)
            => Terms.Fold((Sum: default(Vector3D<double>), Turn: t), static (state, term) => state with { Sum = state.Sum + term.At(state.Turn) }).Sum;

        public static Fin<Harmonic> Validated(Seq<HarmonicTerm> terms)
            => (terms.Map(static (term, index) => Fault.Unless(term.Frequency >= 0 && term.IsFinite, GeometryReason.Range, term, index)).Traverse(identity).As(),
                Fault.Unless(terms.Exists(static term => term.IsMoving), GeometryReason.Degenerate, terms))
                .Apply((_, _) => new Harmonic(terms.Strict(), Seq(0d, double.Tau / Euclid.GreatestCommonDivisor(terms.Filter(static term => term.IsMoving).Map(static term => (long)term.Frequency).ToArray())))).As();
    }

    public sealed record Superformula : AnalyticCurve {
        private Superformula(int symmetryNumerator, int symmetryDenominator, double n1, double n2, double n3, double a, double b, Seq<double> joins) : base(joins)
            => (Symmetry, Exponents, Radii) = ((symmetryNumerator, symmetryDenominator), (n1, n2, n3), (a, b));
        public (int Numerator, int Denominator) Symmetry { get; }
        public (double N1, double N2, double N3) Exponents { get; }
        public (double A, double B) Radii { get; }
        public override Vector3D<double> At(double t) {
            (double sin, double cos) = double.SinCos(Symmetry.Numerator * t / (4d * Symmetry.Denominator));
            double reach = double.Pow(double.Abs(cos / Radii.A), Exponents.N2) + double.Pow(double.Abs(sin / Radii.B), Exponents.N3);
            return Planar(Complex.FromPolarCoordinates(double.Pow(reach, -1d / Exponents.N1), t));
        }

        public static Fin<Superformula> Validated(int symmetryNumerator, int symmetryDenominator, double n1, double n2, double n3, double a, double b)
            => (Fault.Unless(symmetryNumerator >= 1 && symmetryDenominator >= 1, GeometryReason.Count, (symmetryNumerator, symmetryDenominator)),
             Fault.Unless(double.IsFinite(n1) && n1 is not 0d && double.IsFinite(n2) && n2 > 0d && double.IsFinite(n3) && n3 > 0d && double.IsFinite(a) && a > 0d && double.IsFinite(b) && b > 0d, GeometryReason.Range, (n1, n2, n3, a, b)))
                .Apply((_, _) => {
                    double step = double.Tau * symmetryDenominator / symmetryNumerator;
                    long count = 2L * symmetryNumerator / Euclid.GreatestCommonDivisor(symmetryNumerator, 2L * symmetryDenominator);
                    (bool odd, bool even) = (n2 <= 1d, n3 <= 1d);
                    Seq<double> interior = toSeq(Range(odd ? 1L : 2L, (odd ? count / 2 : 0L) + (even ? (count / 2) - 1 : 0L), odd && even ? 1L : 2L)).Map(zero => step * zero);
                    return new Superformula(symmetryNumerator, symmetryDenominator, n1, n2, n3, a, b, Seq(0d) + interior + Seq(step * count));
                }).As();
    }

    public sealed record Intrinsic : AnalyticCurve {
        private const int MostTurns = 1 << 16;
        private static readonly Seq<(double At, double Weight)> s_nodes = Sampled(new GaussLegendreRule(-1d, 1d, 10));
        private readonly Polynomial _curvature;
        private readonly Polynomial _turning;
        private readonly Seq<Complex> _anchors;
        private readonly double _step;
        private readonly int _origin;
        public Intrinsic(Polynomial curvature, ParameterSpan length) : base(Seq(length.Start, length.End)) {
            (_curvature, Length) = (Copied(curvature), length);
            _turning = _curvature.Integrate();
            (double before, double after) = (double.Max(-length.Start, 0d), double.Max(length.End, 0d));
            double bend = Polynomial.Evaluate(double.Max(before, after), [.. _curvature.Coefficients.Select(double.Abs)]);
            _step = (before + after) / double.Clamp(double.Ceiling(bend * (before + after) / double.Tau), 1d, MostTurns);
            _origin = (int)double.Ceiling(before / _step);
            _anchors = (toSeq(Anchored(_turning, -_step, _origin).Tail.Reverse()) + Anchored(_turning, _step, (int)double.Ceiling(after / _step))).Strict();
        }
        public Polynomial Curvature => Copied(_curvature);
        public ParameterSpan Length { get; }
        public override Vector3D<double> At(double t) {
            int anchor = (int)double.Clamp(double.Round(t / _step, MidpointRounding.ToEven), -_origin, _anchors.Count - 1 - _origin);
            return Planar(_anchors[_origin + anchor] + Swept(_turning, _step * anchor, t));
        }

        private static Seq<Complex> Anchored(Polynomial turning, double step, int count)
            => toSeq(Enumerable.Range(0, count)).Map(panel => Swept(turning, step * panel, step * (panel + 1))).Scan(Complex.Zero, static (sum, chord) => sum + chord).Strict();

        private static Complex Swept(Polynomial turning, double start, double end) {
            double half = (end - start) / 2d;
            return half * s_nodes.Fold((Sum: Complex.Zero, Turning: turning, Middle: start + half, Half: half), static (state, node) =>
                state with { Sum = state.Sum + Complex.FromPolarCoordinates(node.Weight, state.Turning.Evaluate(state.Middle + (state.Half * node.At))) }).Sum;
        }

        private static Seq<(double At, double Weight)> Sampled(GaussLegendreRule rule) => toSeq(rule.Abscissas.Zip(rule.Weights).ToArray());

        private static Polynomial Copied(Polynomial source) => new(source.Coefficients.AsEnumerable()) { VariableName = source.VariableName };
    }

    private static Vector3D<double> Planar(Complex point) => new(point.Real, point.Imaginary, 0d);
}
