using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;

namespace Rasm.Geometry.Paths;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record VectorSegment(Complex End) {
    private sealed record Trace(Func<double, Complex> At, Func<double, Complex> Slope, Seq<double> Turns);

    public sealed record Line(Complex End) : VectorSegment(End);

    public sealed record Quadratic(Complex Control, Complex End) : VectorSegment(End);

    public sealed record Cubic(Complex StartControl, Complex EndControl, Complex End) : VectorSegment(End);

    [Description("Arc of an ellipse whose radii grow together where they are too short to reach the end")]
    public sealed record Arc(
        double RadiusX,
        double RadiusY,
        [property: Description("Degrees from the x axis of the path to the x axis of the ellipse")] double RotationDegrees,
        [property: Description("Takes the way round of more than half a turn")] bool Large,
        [property: Description("Turns from the x axis toward the y axis")] bool Sweep,
        Complex End) : VectorSegment(End) {
        [Description("The arc about its center, none where it ends at its start or a radius of 0 makes it a line")]
        public Option<EllipticalArc> Centered(Complex start) {
            (double across, double down) = (double.Abs(RadiusX), double.Abs(RadiusY));
            Complex axis = Complex.FromPolarCoordinates(1d, double.DegreesToRadians(RotationDegrees));
            Complex chord = (End - start) / 2d;
            Complex along = chord * Complex.Conjugate(axis);
            Complex reach = new(along.Real / across, along.Imaginary / down);
            double growth = double.Max(1d, Complex.Abs(reach));
            return start != End && across > 0d && down > 0d && double.IsFinite(growth) ? Some(Turned()) : None;

            EllipticalArc Turned() {
                Complex half = reach / growth;
                double length = Complex.Abs(half);
                double height = double.Sqrt(double.Max(0d, (1d - length) * (1d + length)));
                Complex center = half / length * Complex.ImaginaryOne * (Large == Sweep ? -height : height);
                (Complex x, Complex y) = (across * growth * axis, down * growth * Complex.ImaginaryOne * axis);
                double turn = 2d * double.Atan2(length, height);
                return new(start + chord + center.Real * x + center.Imaginary * y, x, y, (-half - center).Phase, (Large ? double.Tau - turn : turn) * (Sweep ? 1d : -1d));
            }
        }

        internal Arc Transformed(Complex turning, Complex mirroring, Complex end) {
            (double across, double down) = (double.Abs(RadiusX), double.Abs(RadiusY));
            (double turned, double mirrored) = (Complex.Abs(turning), Complex.Abs(mirroring));
            (double x, double y, double degrees) = (turned, mirrored) switch {
                (_, 0d) => (across * turned, down * turned, RotationDegrees + double.RadiansToDegrees(turning.Phase)),
                (0d, _) => (across * mirrored, down * mirrored, double.RadiansToDegrees(mirroring.Phase) - RotationDegrees),
                _ => Stretched(),
            };
            return new(x, y, degrees, Large, Sweep != (mirrored > turned), end);

            (double X, double Y, double Degrees) Stretched() {
                Complex against = mirroring * Complex.FromPolarCoordinates(1d, -2d * double.DegreesToRadians(RotationDegrees));
                (double mean, double apart) = ((across + down) / 2d, (across - down) / 2d);
                (Complex forward, Complex backward) = (turning * mean + against * apart, turning * apart + against * mean);
                (double longer, double shorter) = (Complex.Abs(forward) + Complex.Abs(backward), double.Abs(Complex.Abs(forward) - Complex.Abs(backward)));
                Complex doubled = forward * backward;
                return across >= down
                    ? (longer, shorter, RotationDegrees + double.RadiansToDegrees(doubled.Phase) / 2d)
                    : (shorter, longer, RotationDegrees + double.RadiansToDegrees((-doubled).Phase) / 2d);
            }
        }
    }

    // --- [PLACEMENT]

    internal VectorSegment Transformed(Func<Complex, Complex> place, Complex turning, Complex mirroring)
        => this switch {
            Line => new Line(place(End)),
            Quadratic { Control: var control } => new Quadratic(place(control), place(End)),
            Cubic { StartControl: var first, EndControl: var last } => new Cubic(place(first), place(last), place(End)),
            Arc arc => arc.Transformed(turning, mirroring, place(End)),
        };

    // --- [MEASURES]

    internal double Length(Complex start) {
        Func<double, Complex> slope = Traced(start).Slope;
        return this is Line ? Complex.Abs(End - start) : Integrate.GaussKronrod(share => Complex.Abs(slope(share)), 0d, 1d, 1e-10d);
    }

    internal Seq<Complex> Extremes(Complex start) {
        Trace trace = Traced(start);
        return trace.Turns.Map(trace.At).Add(End);
    }

    private Trace Traced(Complex start) {
        return (this is Arc arc ? arc.Centered(start) : None).Match(
            Some: static held => new Trace(held.At, held.Slope, held.Turns),
            None: () => {
                Cubic curve = Elevated(start);
                (Complex first, Complex middle, Complex last) = (curve.StartControl - start, curve.EndControl - curve.StartControl, End - curve.EndControl);
                return new Trace(
                    share => {
                        double rest = 1d - share;
                        return rest * rest * rest * start + 3d * rest * rest * share * curve.StartControl + 3d * rest * share * share * curve.EndControl + share * share * share * End;
                    },
                    share => 3d * ((1d - share) * (1d - share) * first + 2d * share * (1d - share) * middle + share * share * last),
                    Turning(first.Real, middle.Real, last.Real) + Turning(first.Imaginary, middle.Imaginary, last.Imaginary));
            });

        static Seq<double> Turning(double first, double middle, double last) {
            (Complex one, Complex other) = FindRoots.Quadratic(first, 2d * (middle - first), first - 2d * middle + last);
            return Seq(one, other).Filter(static root => root is { Imaginary: 0d, Real: > 0d and < 1d }).Map(static root => root.Real);
        }
    }

    // --- [CONVERSION]

    internal Fin<ParametricCurve> Curve(Complex start) {
        return this switch {
            Line => Bezier([End]),
            Quadratic { Control: var control } => Bezier([control, End]),
            Cubic { StartControl: var first, EndControl: var last } => Bezier([first, last, End]),
            Arc arc => arc.Centered(start).Match(Some: Elliptical, None: () => Bezier([End])),
        };

        Fin<ParametricCurve> Bezier(Seq<Complex> rest)
            => ControlNet.Bezier([rest.Count], start.Cons(rest).Map(Flat).Strict()).Bind(ParametricCurve.Spline.Validated).Map<ParametricCurve>(static spline => spline);

        static Fin<ParametricCurve> Elliptical(EllipticalArc arc)
            => ParameterSpan.Validated(double.Sign(arc.Sweep) * arc.Start, double.Sign(arc.Sweep) * arc.Start + double.Abs(arc.Sweep))
                .Bind(angle => ParametricCurve.Spline.Ellipse(Flat(arc.Center), Flat(arc.AxisX), Flat(double.Sign(arc.Sweep) * arc.AxisY), angle)).Map<ParametricCurve>(static spline => spline);

        static Vector3D<double> Flat(Complex at) => new(at.Real, at.Imaginary, 0d);
    }

    internal Seq<VectorSegment> Cubics(Complex start, double tolerance)
        => this switch {
            Line or Cubic => [this],
            Quadratic => [Elevated(start)],
            Arc arc => arc.Centered(start).Match<Seq<VectorSegment>>(Some: held => held.Cubics(End, tolerance), None: () => [new Line(End)]),
        };

    private Cubic Elevated(Complex start)
        => this switch {
            Cubic cubic => cubic,
            Quadratic { Control: var control } => new Cubic((start + 2d * control) / 3d, (End + 2d * control) / 3d, End),
            Line or Arc => new Cubic((2d * start + End) / 3d, (start + 2d * End) / 3d, End),
        };
}
