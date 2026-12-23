using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record AnalyticCurve {
    public sealed record Intrinsic : AnalyticCurve {
        private readonly Polynomial _curvature;
        private readonly Polynomial _turning;
        private readonly Seq<Complex> _anchors;
        private readonly double _first;
        private readonly double _step;
        private readonly double _relativeAccuracy;
        private readonly Complex _origin;

        public Polynomial Curvature => Copied(_curvature);
        public ParameterSpan Length { get; }

        private Intrinsic(Polynomial curvature, ParameterSpan length, double relativeAccuracy, int maxAnchors) : base(Seq(length.Start, length.End)) {
            (_curvature, Length, _first, _relativeAccuracy) = (Copied(curvature), length, double.Min(length.Start, 0d), relativeAccuracy);
            _turning = _curvature.Integrate();
            double reach = double.Max(length.End, 0d) - _first;
            double bend = Polynomial.Evaluate(double.Max(-_first, length.End), [.. _curvature.Coefficients.Select(double.Abs)]);
            int turns = (int)double.Clamp(double.Ceiling(bend * reach / double.Tau), 1d, maxAnchors);
            _step = reach / turns;
            _anchors = toSeq(Enumerable.Range(0, turns)).Map(turn => Swept(_first + _step * turn, _first + _step * (turn + 1))).Scan(Complex.Zero, static (sum, chord) => sum + chord).Strict();
            _origin = Reached(0d);
        }

        public double SignedCurvatureAt(double t) => _curvature.Evaluate(t);
        public override Vector3D<double> At(double t) => Planar(Reached(t) - _origin);
        public override Vector3D<double> Derivative(double t) => Planar(Complex.FromPolarCoordinates(1d, _turning.Evaluate(t)));
        public override Vector3D<double> SecondDerivative(double t) => Planar(Complex.ImaginaryOne * _curvature.Evaluate(t) * Complex.FromPolarCoordinates(1d, _turning.Evaluate(t)));
        public override double CurvatureAt(double t) => double.Abs(_curvature.Evaluate(t));
        public override double ArcLength(ParameterSpan span, double relativeAccuracy = 1e-10d) => span.Length;

        [MethodShape]
        public static Fin<Intrinsic> Validated(Polynomial curvature, ParameterSpan length, Option<double> relativeAccuracy = default, Option<int> maxAnchors = default)
            => (guard<Error>(curvature.Coefficients.All(double.IsFinite), () => new GeometryReason.Range<Polynomial>(curvature)).ToFin(),
                relativeAccuracy.Match(
                    Some: static value => guard<Error>(value is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(value)).ToFin().Map(_ => value),
                    None: static () => 1e-10d),
                maxAnchors.Match(
                    Some: static value => guard<Error>(value >= 1, () => new GeometryReason.Range<int>(value)).ToFin().Map(_ => value),
                    None: static () => 1 << 16))
                .Apply((_, accuracy, limit) => new Intrinsic(curvature, length, accuracy, limit)).As();

        private Complex Reached(double t) {
            int anchor = (int)double.Clamp(double.Round((t - _first) / _step, MidpointRounding.ToEven), 0d, _anchors.Count - 1);
            return _anchors[anchor] + Swept(_first + _step * anchor, t);
        }

        private Complex Swept(double start, double end)
            => start == end ? Complex.Zero : ContourIntegrate.GaussKronrod(at => Complex.FromPolarCoordinates(1d, _turning.Evaluate(at)), start, end, _relativeAccuracy);

        private static Polynomial Copied(Polynomial source) => new(source.Coefficients.AsEnumerable()) { VariableName = source.VariableName };
    }
}
