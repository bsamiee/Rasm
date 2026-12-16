using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ParameterSpan {
    public double Start { get; }
    public double End { get; }
    public double Length => End - Start;

    [MethodShape]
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
        internal double Speed => (Fixed + (double)Side.Sign * Rolling) / Rolling;
    }
}

public readonly record struct HarmonicTerm(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine) {
    internal bool IsFinite => Cosine.IsFinite && Sine.IsFinite;
    internal bool IsMoving => Frequency > 0 && IsFinite && (Cosine.IsNonZero || Sine.IsNonZero);

    internal Vector3D<double> At(double t) {
        (double sin, double cos) = double.SinCos(Frequency * t);
        return cos * Cosine + sin * Sine;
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
                line: static (pen, _) => new Complex(pen.Radius * pen.Turn, pen.Radius) - pen.Arm * new Complex(double.Sin(pen.Turn), double.Cos(pen.Turn)),
                circle: static (pen, circle) => Complex.FromPolarCoordinates(pen.Radius * circle.Speed, pen.Turn) - Complex.FromPolarCoordinates(circle.Side.Sign * pen.Arm, circle.Side.Sign * circle.Speed * pen.Turn)));

        [MethodShape]
        public static Fin<Trochoid> Validated(Roll roll, double rollingRadius, double arm)
            => (Fault.Unless(double.IsFinite(rollingRadius) && rollingRadius > 0d && double.IsFinite(arm) && arm >= 0d, GeometryReason.Range, (rollingRadius, arm)), roll.Switch(
                arm == rollingRadius,
                line: static (_, line) => Fault.Unless(line.Arches is >= 1 and < int.MaxValue, GeometryReason.Count, line.Arches).Map(_ => toSeq(Generate.LinearSpaced(line.Arches + 1, 0d, double.Tau * line.Arches))),
                circle: static (rimmed, circle) =>
                    from valid in (Fault.Unless(circle.Fixed >= 1 && circle.Rolling >= 1, GeometryReason.Count, (circle.Fixed, circle.Rolling)),
                         Fault.Unless(circle.Side == RollSide.Outside || (circle.Fixed != circle.Rolling && !(rimmed && circle.Fixed == 2L * circle.Rolling)), GeometryReason.Degenerate, (circle.Side, circle.Fixed, circle.Rolling)))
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
        public override Vector3D<double> At(double t) => Terms.AsSpan().Reduced(t, default, static (turn, term) => term.At(turn), static (held, next) => held + next);

        [MethodShape]
        public static Fin<Harmonic> Validated(Seq<HarmonicTerm> terms)
            => (terms.Map(static (term, index) => Fault.Unless(term.Frequency >= 0 && term.IsFinite, GeometryReason.Range, term, index)).Traverse(identity).As(),
                Fault.Unless(terms.Exists(static term => term.IsMoving), GeometryReason.Degenerate, terms))
                .Apply((_, _) => new Harmonic(terms.Strict(), Seq(0d, double.Tau / Euclid.GreatestCommonDivisor(terms.Filter(static term => term.IsMoving).Map(static term => (long)term.Frequency).ToArray())))).As();
    }

    public sealed record Superformula : AnalyticCurve {
        private Superformula((int, int) symmetry, (double, double, double) exponents, (double, double) radii, Seq<double> joins) : base(joins)
            => (Symmetry, Exponents, Radii) = (symmetry, exponents, radii);
        public (int Numerator, int Denominator) Symmetry { get; }
        public (double N1, double N2, double N3) Exponents { get; }
        public (double A, double B) Radii { get; }
        public override Vector3D<double> At(double t) {
            (double sin, double cos) = double.SinCos(Symmetry.Numerator * t / (4d * Symmetry.Denominator));
            double reach = double.Pow(double.Abs(cos / Radii.A), Exponents.N2) + double.Pow(double.Abs(sin / Radii.B), Exponents.N3);
            return Planar(Complex.FromPolarCoordinates(double.Pow(reach, -1d / Exponents.N1), t));
        }

        [MethodShape]
        public static Fin<Superformula> Validated((int Numerator, int Denominator) symmetry, (double N1, double N2, double N3) exponents, (double A, double B) radii)
            => (Fault.Unless(symmetry is ( >= 1, >= 1), GeometryReason.Count, symmetry),
             Fault.Unless(double.IsFinite(exponents.N1) && exponents is (not 0d, > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), GeometryReason.Range, exponents),
             Fault.Unless(radii is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), GeometryReason.Range, radii),
             Fault.Unless(Seq(
                     double.Min(double.Pow(double.Sqrt(0.5d) / radii.A, exponents.N2), double.Pow(double.Sqrt(0.5d) / radii.B, exponents.N3)),
                     double.Pow(radii.A, -exponents.N2) + double.Pow(radii.B, -exponents.N3))
                 .ForAll(reach => double.IsFinite(double.Pow(reach, -1d / exponents.N1))), GeometryReason.Range, (exponents, radii)))
                .Apply((_, _, _, _) => {
                    double step = double.Tau * symmetry.Denominator / symmetry.Numerator;
                    long count = 2L * symmetry.Numerator / Euclid.GreatestCommonDivisor(symmetry.Numerator, 2L * symmetry.Denominator);
                    (bool odd, bool even) = (exponents.N2 <= 1d, exponents.N3 <= 1d);
                    Seq<double> interior = toSeq(Range(odd ? 1L : 2L, (odd ? count / 2 : 0L) + (even ? count / 2 - 1 : 0L), odd && even ? 1L : 2L)).Map(zero => step * zero);
                    return new Superformula(symmetry, exponents, radii, Seq(0d) + interior + Seq(step * count));
                }).As();
    }

    public sealed record Intrinsic : AnalyticCurve {
        private readonly Polynomial _curvature;
        private readonly Polynomial _turning;
        private readonly Seq<Complex> _anchors;
        private readonly double _first;
        private readonly double _step;
        private readonly Complex _origin;
        private Intrinsic(Polynomial curvature, ParameterSpan length) : base(Seq(length.Start, length.End)) {
            (_curvature, Length, _first) = (Copied(curvature), length, double.Min(length.Start, 0d));
            _turning = _curvature.Integrate();
            double reach = double.Max(length.End, 0d) - _first;
            double bend = Polynomial.Evaluate(double.Max(-_first, length.End), [.. _curvature.Coefficients.Select(double.Abs)]);
            int turns = (int)double.Clamp(double.Ceiling(bend * reach / double.Tau), 1d, 1 << 16);
            _step = reach / turns;
            _anchors = toSeq(Enumerable.Range(0, turns)).Map(turn => Swept(_first + _step * turn, _first + _step * (turn + 1))).Scan(Complex.Zero, static (sum, chord) => sum + chord).Strict();
            _origin = Reached(0d);
        }
        public Polynomial Curvature => Copied(_curvature);
        public ParameterSpan Length { get; }
        public override Vector3D<double> At(double t) => Planar(Reached(t) - _origin);

        [MethodShape]
        public static Fin<Intrinsic> Validated(Polynomial curvature, ParameterSpan length)
            => Fault.Unless(curvature.Coefficients.All(double.IsFinite), GeometryReason.Range, curvature).Map(_ => new Intrinsic(curvature, length));

        private Complex Reached(double t) {
            int anchor = (int)double.Clamp(double.Round((t - _first) / _step, MidpointRounding.ToEven), 0d, _anchors.Count - 1);
            return _anchors[anchor] + Swept(_first + _step * anchor, t);
        }

        private Complex Swept(double start, double end) => ContourIntegrate.GaussKronrod(at => Complex.FromPolarCoordinates(1d, _turning.Evaluate(at)), start, end);

        private static Polynomial Copied(Polynomial source) => new(source.Coefficients.AsEnumerable()) { VariableName = source.VariableName };
    }

    private static Vector3D<double> Planar(Complex point) => new(point.Real, point.Imaginary, 0d);
}
