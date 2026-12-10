using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ParameterSpan {
    public double Start { get; }
    public double End { get; }
    public double Length => End - Start;

    public static Fin<ParameterSpan> Validated(double start, double end) =>
        (Fault.Unless(double.IsFinite(start) && double.IsFinite(end) && double.IsFinite(end - start), GeometryRule.Range, (start, end)),
         Fault.Unless(start < end, GeometryRule.Order, (start, end)))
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
    public sealed record Circle(int Fixed, int Rolling, RollSide Side) : Roll;
}

public sealed record HarmonicTerm(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine);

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

        public override Vector3D<double> At(double t) =>
            Planar(Roll.Switch(
                (Radius: RollingRadius, Arm, Turn: t),
                line: static (pen, _) => new Complex((pen.Radius * pen.Turn) - (pen.Arm * double.Sin(pen.Turn)), pen.Radius - (pen.Arm * double.Cos(pen.Turn))),
                circle: static (pen, circle) => ((circle.Fixed + ((double)circle.Side.Sign * circle.Rolling)) / circle.Rolling) switch {
                    var speed => (pen.Radius * speed * Complex.FromPolarCoordinates(1d, pen.Turn)) - (circle.Side.Sign * Complex.FromPolarCoordinates(pen.Arm, circle.Side.Sign * speed * pen.Turn)),
                }));

        public static Fin<Trochoid> Validated(Roll roll, double rollingRadius, double arm) =>
            (Fault.Unless(double.IsFinite(rollingRadius) && rollingRadius > 0d && double.IsFinite(arm) && arm >= 0d, GeometryRule.Range, (rollingRadius, arm)), roll.Switch(
                line: static line => Fault.Unless(line.Arches is >= 1 and < int.MaxValue, GeometryRule.Count, line.Arches).Map(_ => toSeq(Generate.LinearSpaced(line.Arches + 1, 0d, double.Tau * line.Arches))),
                circle: static circle =>
                    from valid in (Fault.Unless(circle.Fixed >= 1 && circle.Rolling >= 1, GeometryRule.Count, (circle.Fixed, circle.Rolling)),
                         Fault.Unless(circle.Side == RollSide.Outside || (circle.Fixed != circle.Rolling && circle.Fixed != 2L * circle.Rolling), GeometryRule.Degenerate, (circle.Side, circle.Fixed, circle.Rolling)))
                            .Apply(static (_, _) => unit).As()
                    let gcd = Euclid.GreatestCommonDivisor(circle.Fixed, circle.Rolling)
                    let petals = circle.Fixed / gcd
                    from count in Fault.Unless(petals < int.MaxValue, GeometryRule.Count, (circle.Fixed, circle.Rolling))
                    select toSeq(Generate.LinearSpaced((int)petals + 1, 0d, double.Tau * circle.Rolling / gcd))))
                .Apply((_, joins) => new Trochoid(roll, rollingRadius, arm, joins)).As();
    }

    public sealed record Harmonic : AnalyticCurve {
        private Harmonic(Seq<HarmonicTerm> terms, Seq<double> joins) : base(joins) => Terms = terms;
        public Seq<HarmonicTerm> Terms { get; }
        public override Vector3D<double> At(double t) =>
            Terms.Fold(new Vector3D<double>(0d, 0d, 0d), (sum, term) => double.SinCos(term.Frequency * t) switch { var (sin, cos) => sum + (cos * term.Cosine) + (sin * term.Sine) });

        public static Fin<Harmonic> Validated(Seq<HarmonicTerm> terms) =>
            terms.Filter(static term => term.Frequency > 0 && term.Cosine.IsFinite && term.Sine.IsFinite && (term.Cosine.IsNonZero || term.Sine.IsNonZero)).Map(static term => (long)term.Frequency) switch {
                var moving => (
                        terms.Map(static (term, index) => Fault.Unless(term.Frequency >= 0 && term.Cosine.IsFinite && term.Sine.IsFinite, GeometryRule.Range, term, index)).Traverse(static held => held).As(),
                        Fault.Unless(!moving.IsEmpty, GeometryRule.Degenerate, moving))
                    .Apply((_, _) => new Harmonic(terms, Seq(0d, double.Tau / Euclid.GreatestCommonDivisor(moving.ToArray())))).As(),
            };
    }

    public sealed record Superformula : AnalyticCurve {
        private Superformula(int symmetryNumerator, int symmetryDenominator, double n1, double n2, double n3, double a, double b, Seq<double> joins) : base(joins) =>
            (Symmetry, Exponents, Radii) = ((symmetryNumerator, symmetryDenominator), (n1, n2, n3), (a, b));
        public (int Numerator, int Denominator) Symmetry { get; }
        public (double N1, double N2, double N3) Exponents { get; }
        public (double A, double B) Radii { get; }
        public override Vector3D<double> At(double t) =>
            double.SinCos(Symmetry.Numerator * t / (4d * Symmetry.Denominator)) switch {
                var (sin, cos) => Planar(Complex.FromPolarCoordinates(
                    double.Pow(double.Pow(double.Abs(cos / Radii.A), Exponents.N2) + double.Pow(double.Abs(sin / Radii.B), Exponents.N3), -1d / Exponents.N1), t)),
            };

        public static Fin<Superformula> Validated(int symmetryNumerator, int symmetryDenominator, double n1, double n2, double n3, double a, double b) =>
            (Fault.Unless(symmetryNumerator >= 1 && symmetryDenominator >= 1, GeometryRule.Count, (symmetryNumerator, symmetryDenominator)),
             Fault.Unless(double.IsFinite(n1) && n1 is not 0d && double.IsFinite(n2) && n2 > 0d && double.IsFinite(n3) && n3 > 0d && double.IsFinite(a) && a > 0d && double.IsFinite(b) && b > 0d, GeometryRule.Range, (n1, n2, n3, a, b)))
                .Apply((_, _) => {
                    double step = double.Tau * symmetryDenominator / symmetryNumerator;
                    long count = 2L * symmetryNumerator / Euclid.GreatestCommonDivisor(symmetryNumerator, 2L * symmetryDenominator);
                    (bool odd, bool even) = (n2 <= 1d, n3 <= 1d);
                    Seq<double> interior = toSeq(Range(odd ? 1L : 2L, (odd ? count / 2 : 0L) + (even ? (count / 2) - 1 : 0L), odd && even ? 1L : 2L)).Map(zero => step * zero);
                    return new Superformula(symmetryNumerator, symmetryDenominator, n1, n2, n3, a, b, Seq(0d) + interior + Seq(step * count));
                }).As();
    }

    public sealed record Intrinsic : AnalyticCurve {
        private readonly Polynomial _curvature;
        public Intrinsic(Polynomial curvature, ParameterSpan length) : base(Seq(length.Start, length.End)) {
            _curvature = Copied(curvature);
            Length = length;
            Turning = _curvature.Integrate();
        }
        public Polynomial Curvature => Copied(_curvature);
        public ParameterSpan Length { get; }
        private Polynomial Turning { get; }
        public override Vector3D<double> At(double t) => Planar(ContourIntegrate.GaussKronrod(u => Complex.FromPolarCoordinates(1d, Turning.Evaluate(u)), 0d, t));

        private static Polynomial Copied(Polynomial source) => new(source.Coefficients.AsEnumerable()) { VariableName = source.VariableName };
    }

    private static Vector3D<double> Planar(Complex point) => new(point.Real, point.Imaginary, 0d);
}
