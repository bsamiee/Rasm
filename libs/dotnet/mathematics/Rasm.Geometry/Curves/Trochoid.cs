using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Roll {
    public sealed record Line(int Arches) : Roll;
    public sealed record Inside(int Fixed, int Rolling) : Roll;
    public sealed record Outside(int Fixed, int Rolling) : Roll;
}

public closed partial record AnalyticCurve {
    public sealed record Trochoid : AnalyticCurve {
        private readonly double _orbit;
        private readonly double _speed;
        private readonly double _offset;

        private Trochoid(Roll roll, double radius, double arm, double ratio, Seq<double> joins) : base(joins) {
            (Roll, RollingRadius, Arm) = (roll, radius, arm);
            (_orbit, _speed, _offset) = roll is Roll.Inside
                ? (radius * (ratio - 1d), 1d - ratio, -arm)
                : (radius * (ratio + 1d), 1d + ratio, arm);
        }

        public Roll Roll { get; }
        public double RollingRadius { get; }
        public double Arm { get; }

        public override Vector3D<double> At(double t)
            => Planar(Roll is Roll.Line
                ? new Complex(RollingRadius * t, RollingRadius) - Complex.ImaginaryOne * Complex.FromPolarCoordinates(Arm, -t)
                : Complex.FromPolarCoordinates(_orbit, t) - Complex.FromPolarCoordinates(_offset, _speed * t));

        public override Vector3D<double> Derivative(double t)
            => Planar(Roll is Roll.Line
                ? new Complex(RollingRadius, 0d) - Complex.FromPolarCoordinates(Arm, -t)
                : Complex.ImaginaryOne * (Complex.FromPolarCoordinates(_orbit, t) - Complex.FromPolarCoordinates(_offset * _speed, _speed * t)));

        public override Vector3D<double> SecondDerivative(double t)
            => Planar(Roll is Roll.Line
                ? Complex.ImaginaryOne * Complex.FromPolarCoordinates(Arm, -t)
                : -Complex.FromPolarCoordinates(_orbit, t) + Complex.FromPolarCoordinates(_offset * _speed * _speed, _speed * t));

        [MethodShape]
        public static Fin<Trochoid> Validated(Roll roll, double rollingRadius, double arm) {
            (int teeth, int wheel) = roll switch {
                Roll.Line line => (line.Arches, 1),
                Roll.Inside inside => (inside.Fixed, inside.Rolling),
                Roll.Outside outside => (outside.Fixed, outside.Rolling),
            };
            double extent = roll switch {
                Roll.Line => rollingRadius * double.Tau * teeth,
                Roll.Inside => rollingRadius * double.Abs((double)teeth / wheel - 1d),
                Roll.Outside => rollingRadius * ((double)teeth / wheel + 1d),
            } + arm;
            return from valid in (guard<Error>(rollingRadius is > 0d and < double.PositiveInfinity && arm is >= 0d and < double.PositiveInfinity && (wheel < 1 || double.IsFinite(extent)),
                        () => new GeometryReason.Range<(double, double)>((rollingRadius, arm))).ToFin(),
                    guard<Error>(teeth >= 1 && wheel >= 1, () => new GeometryReason.Cardinality<Roll>(roll)).ToFin(),
                    guard<Error>(roll is not Roll.Inside || (teeth != wheel && !(arm == rollingRadius && teeth == 2L * wheel)),
                        () => new GeometryReason.Degenerate<Roll>(roll)).ToFin())
                   .Apply(static (_, _, _) => unit).As()
                   let divisor = Euclid.GreatestCommonDivisor(teeth, wheel)
                   let arches = teeth / divisor
                   from fits in guard<Error>(arches < System.Array.MaxLength, () => new GeometryReason.Cardinality<Roll>(roll)).ToFin()
                   let turns = roll is Roll.Line ? arches : wheel / divisor
                   select new Trochoid(roll, rollingRadius, arm, (double)teeth / wheel, toSeq(Generate.LinearSpaced((int)arches + 1, 0d, double.Tau * turns)));
        }
    }
}
