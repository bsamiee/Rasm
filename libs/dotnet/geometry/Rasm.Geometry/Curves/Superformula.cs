using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record AnalyticCurve {
    public sealed record Superformula : AnalyticCurve {
        public (int Numerator, int Denominator) Symmetry { get; }
        public (double N1, double N2, double N3) Exponents { get; }
        public (double A, double B) Radii { get; }

        private Superformula((int, int) symmetry, (double, double, double) exponents, (double, double) radii, Seq<double> joins) : base(joins)
            => (Symmetry, Exponents, Radii) = (symmetry, exponents, radii);

        public override Vector3D<double> At(double t) {
            (double x, double y) = Polar(t);
            return new(x, y, 0d);
        }

        public override Vector3D<double> Derivative(double t) {
            (DScalar1<double> x, DScalar1<double> y) = Polar(DScalar1<double>.Variables(t));
            return new(x.G(0), y.G(0), 0d);
        }

        public override Vector3D<double> SecondDerivative(double t) {
            (DDScalar1<double> x, DDScalar1<double> y) = Polar(DDScalar1<double>.Variables(t));
            return new(x.H(0, 0), y.H(0, 0), 0d);
        }

        private (T X, T Y) Polar<T>(T at) where T : IFloatingPointIeee754<T> {
            (T sin, T cos) = T.SinCos(T.CreateChecked(Symmetry.Numerator / (4d * Symmetry.Denominator)) * at);
            T radius = T.Pow(Power(cos / T.CreateChecked(Radii.A), Exponents.N2)
                + Power(sin / T.CreateChecked(Radii.B), Exponents.N3), T.CreateChecked(-1d / Exponents.N1));
            (T y, T x) = T.SinCos(at);
            return (radius * x, radius * y);

            static T Power(T value, double exponent) => exponent switch {
                2d => value * value,
                _ when T.IsZero(value) => T.Zero,
                1d => T.Abs(value),
                _ => T.Pow(T.Abs(value), T.CreateChecked(exponent)),
            };
        }

        [MethodShape]
        public static Fin<Superformula> Validated((int Numerator, int Denominator) symmetry, (double N1, double N2, double N3) exponents, (double A, double B) radii)
            => from valid in (guard<Error>(symmetry is ( >= 1, >= 1), () => new GeometryReason.Cardinality<(int, int)>(symmetry)).ToFin(),
                    guard<Error>(double.IsFinite(exponents.N1) && exponents is (not 0d, > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                        () => new GeometryReason.Range<(double, double, double)>(exponents)).ToFin(),
                    guard<Error>(radii is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                        () => new GeometryReason.Range<(double, double)>(radii)).ToFin(),
                    guard<Error>(Seq(
                        double.Min(double.Pow(double.Sqrt(0.5d) / radii.A, exponents.N2), double.Pow(double.Sqrt(0.5d) / radii.B, exponents.N3)),
                        double.Pow(radii.A, -exponents.N2) + double.Pow(radii.B, -exponents.N3))
                        .ForAll(reach => double.IsFinite(double.Pow(reach, -1d / exponents.N1))),
                            () => new GeometryReason.Range<((double, double, double), (double, double))>((exponents, radii))).ToFin())
                    .Apply(static (_, _, _, _) => unit).As()
               let step = double.Tau * symmetry.Denominator / symmetry.Numerator
               let count = 2L * symmetry.Numerator / Euclid.GreatestCommonDivisor(symmetry.Numerator, 2L * symmetry.Denominator)
               let odd = exponents.N2 <= 1d
               let even = exponents.N3 <= 1d
               let corners = (odd ? count / 2 : 0L) + (even ? count / 2 - 1 : 0L)
               from fits in guard<Error>(corners <= System.Array.MaxLength - 2, () => new GeometryReason.Cardinality<long>(corners)).ToFin()
               let interior = toSeq(Range(odd ? 1L : 2L, corners, odd && even ? 1L : 2L)).Map(zero => step * zero)
               select new Superformula(symmetry, exponents, radii, Seq(0d) + interior + Seq(step * count));
    }
}
