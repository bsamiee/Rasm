using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Arches.Modeling.Profiles;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Strokes {

    // --- [POINTS]

    public static Complex Foot { get; } = new(-0.5, 0d);

    public static Complex Apex(Complex center, double radius) {
        double offset = double.Abs(center.Real);
        return new(0d, center.Imaginary + double.Sqrt(radius - offset) * double.Sqrt(radius + offset));
    }

    private static Complex Beyond(Complex center, Complex through, double radius) => center + (center - through) * (radius / Complex.Abs(center - through));

    // --- [ARCS]

    public static Seq<ArcTurn> Centered(double offset, double rise) => [new ArcTurn.To(new(offset, rise / 2d - (0.25 + offset) / (2d * rise)), new(0d, rise))];

    public static Seq<ArcTurn> Gothic(double rise) => [new ArcTurn.To(rise * rise - 0.25, new(0d, rise))];

    public static Seq<ArcTurn> Ogee(double rise, double haunch) {
        (Complex center, Complex crown, double reach) = (Foot + haunch, new(0d, rise), 0.25 + rise * rise);
        Complex turn = Foot + (crown - Foot) * (haunch / reach);
        return [new ArcTurn.To(center, turn), new ArcTurn.To(center + (turn - center) * (reach / haunch), crown)];
    }

    public static Seq<ArcTurn> ReverseOgee(double rise)
        => [
            new ArcTurn.To(new(Foot.Real, rise / 4d + 1d / (16d * rise)), new(Foot.Real / 2d, rise / 2d)),
            new ArcTurn.To(new(0d, 3d * rise / 4d - 1d / (16d * rise)), new(0d, rise)),
        ];

    public static Seq<ArcTurn> Haunched(Complex haunch, Complex crown) {
        Complex turn = Beyond(haunch, crown, Complex.Abs(Foot - haunch));
        return [new ArcTurn.To(haunch, turn), new ArcTurn.To(crown, Apex(crown, Complex.Abs(turn - crown)))];
    }

    public static Seq<ArcTurn> ThreeCentered(double rise) {
        double ratio = 2d * rise;
        double diagonal = double.Hypot(1d, ratio);
        double haunch = rise / 2d * diagonal * (1d + ratio / (diagonal + 1d)) - 0.5;
        return Haunched(haunch, new(0d, haunch / ratio));
    }

    public static ArchProfile FourCentered(double rise) {
        double quarter = -Foot.Real / 2d;
        Complex apex = new(0d, rise);
        double slope = rise / quarter;
        double intercept = (rise - 0.5) * (rise + 0.5) / (2d * quarter);
        double quadratic = (slope - 1d) * (slope + 1d);
        double linear = -slope * intercept;
        double constant = 4d * quarter * quarter - intercept * intercept;
        double depth = slope > 1d ? (linear + double.Sqrt(linear * linear + quadratic * constant)) / quadratic : 0d;
        Complex crown = new(quarter, -depth);
        Complex joint = slope > 1d ? Beyond(-quarter, crown, quarter) : new(-quarter, quarter);
        CircularArc haunch = new(-quarter, Foot, (joint + quarter).Phase - double.Pi);
        return slope > 1d
            ? new ArchProfile(new ProfileLine.Struck(ArcChain.Validated([
                haunch, new CircularArc(crown, joint, -2d * double.Asin(Complex.Abs(apex - joint) / (2d * Complex.Abs(joint - crown)))),
            ], ArchProfile.Tolerance).ThrowIfFail()))
            : new ArchProfile(new ProfileLine.Struck(ArcChain.Validated([haunch], ArchProfile.Tolerance).ThrowIfFail(), Some(apex)));
    }

    public static Seq<ArcTurn> FiveCentered(double rise) {
        double width = -Foot.Real;
        return rise.AlmostEqualRelative(width, ArchProfile.Tolerance) ? Centered(0d, width) : TangentArcs(width - rise);

        Seq<ArcTurn> TangentArcs(double difference) {
            double sum = width + rise;
            Complex spring = -sum / width;
            Complex top = new(0d, -sum / rise);
            PlanarCircle springing = new(spring, (width + 2d * rise) / (2d * width));
            PlanarCircle crowning = new(top, (2d * width + rise) / (2d * rise));
            Complex center = springing.Crossings(crowning, ArchProfile.Tolerance).MaxBy(static at => at.Imaginary);
            return [
                new ArcTurn.To(spring * difference, Beyond(spring, center, rise * (rise / width) / difference) * difference),
                new ArcTurn.To(center * difference, Beyond(center, top, sum / (2d * difference)) * difference),
                new ArcTurn.To(top * difference, new(0d, rise)),
            ];
        }
    }

    // --- [FOILS]

    public static ArchProfile QuarterFoils(ArchCrown crown) {
        Complex turn = new(-0.25, 0.25);
        Complex center = new(crown.Center / 2d, 0.25);
        Complex apex = Apex(center, Complex.Abs(turn - center));
        return ArchProfile.Of([new ArcTurn.To(Foot / 2d, turn), new ArcTurn.To(center, apex)], Gothic(apex.Imaginary));
    }

    public static ArchProfile Foils(ArchCrown crown, int lobes, double lift = 0d) {
        double below = double.Atan(lift);
        int divisions = lobes - 1;
        double step = (crown.Sweep + below) / divisions;
        double chord = 2d * double.Sin(step / 2d);
        double enclosing = 0.5 * double.Hypot(1d, lift);
        PlanarCircle wheel = new(new(crown.Center * enclosing / (1d - crown.Center + chord), 0.5 * lift), enclosing / (1d - crown.Center + chord));
        Complex Center(int lobe) => wheel.Center + Complex.FromPolarCoordinates(wheel.Radius, double.Pi + below - step * lobe);
        double reach = chord * wheel.Radius;
        Seq<ArcTurn> line = toSeq(Range(0, lobes / 2)).Map(static pair => 2 * pair)
            .Map(ArcTurn (at) => {
                Complex center = Center(at);
                return new ArcTurn.To(center, at + 1 == divisions ? Apex(center, reach) : Center(at + 1)) { Sense = -1 };
            });
        Complex lastCusp = Center(divisions - 1);
        return ArchProfile.Of(
            int.IsEvenInteger(lobes) ? line : line.Add(CrownLobe(crown == ArchCrown.Pointed ? -Complex.Conjugate(lastCusp) : Center(divisions), lastCusp)),
            crown == ArchCrown.Pointed ? Gothic(double.Sqrt(0.25 + wheel.Center.Real)) : Centered(0d, wheel.Center.Imaginary + enclosing),
            Some(wheel));
    }

    private static ArcTurn.To CrownLobe(Complex center, Complex start) => new(center, Apex(center, Complex.Abs(start - center)));

    // --- [CURVES]

    public static ArchProfile Level { get; } = new(new ProfileLine.Traced(
        -Foot.Real,
        static t => (Foot * (1d - t), Complex.One),
        static (_, frame, span) => Calls.Of<Curve>(() => new LineCurve(frame.PointAt(Foot.Real * span, 0d), frame.PointAt(-Foot.Real * span, 0d)))));

    public static ArchProfile Cambered(double rise) => rise is 0d ? Level : new(CamberedLine(rise));

    private static ProfileLine CamberedLine(double rise) {
        double ratio = rise / -Foot.Real;
        double center = rise / 2d + Foot.Real / (2d * ratio);
        double weight = (1d - ratio * ratio) / (1d + ratio * ratio);
        Fin<RationalQuadratic> Segment(double scale) => RationalQuadratic.Validated(
            new(Foot.Real * scale, 0d, 0d), new(0d, rise * (1d + 1d / weight) * scale, 0d), new(-Foot.Real * scale, 0d, 0d), weight);
        IO<Curve> Draw(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => IO.lift(Segment(span)).Bind(segment => new CurveForm.Placed(segment).Single(conditions, frame));

        return double.IsFinite(center)
            ? new ProfileLine.Struck(ArcChain.Validated([new(new(0d, center), Foot, -2d * double.Atan(ratio))], ArchProfile.Tolerance).ThrowIfFail()) {
                Form = Some<Func<Conditions, Rhino.Geometry.Plane, double, IO<Curve>>>(Draw),
            }
            : new ProfileLine.Traced(-Foot.Real, share => (new Complex(Foot.Real * (1d - share), rise * share * (2d - share)), Complex.One), Draw);
    }

    public static double LightestChain { get; } = Hung(Brent.FindRoot(static half => half * double.Tanh(half) - 1d, 1d, 2d));

    private static double Hung(double half) {
        double sag = double.Sinh(half / 2d);
        return sag * (sag / half);
    }

    public static ArchProfile Catenary(double rise) {
        double target = double.Log(rise);
        double high = double.Max(2d, target + double.Log(double.Max(2d, target)) + 4d);
        double hung = -Foot.Real / Brent.FindRoot(
            half => 2d * double.Log(double.Sinh(half / 2d)) - double.Log(half) - target,
            1e-6, high, accuracy: 1e-12);
        double length = double.Hypot(rise, double.Sqrt(rise) * double.Sqrt(2d * hung));
        return new(new ProfileLine.Traced(length,
            share => {
                double fromCrown = (1d - share) * length;
                double sag = fromCrown * (fromCrown / (double.Hypot(hung, fromCrown) + hung));
                double ratio = fromCrown / hung;
                double abscissa = double.IsFinite(ratio) ? double.Asinh(ratio) : double.Log(fromCrown) + double.Log(2d / hung);
                Complex point = share is 0d ? Foot : new(-hung * abscissa, rise - sag);
                return (point, new Complex(hung, fromCrown));
            },
            (conditions, frame, span) => new CurveFit.Catenary(frame.YAxis, new CatenaryShape.Through(frame.PointAt(0d, rise * span)))
                .Single(conditions, [frame.PointAt(Foot.Real * span, 0d), frame.PointAt(-Foot.Real * span, 0d)])));
    }

    public static ArchProfile Parabola(double rise) {
        double slope = 4d * rise;
        double Length(double x) => (x * double.Hypot(1d, slope * x) + double.Asinh(slope * x) / slope) / 4d;
        return new(ProfileLine.Traced.Measured(
            along => {
                double x = 1d - along;
                return (new Complex(-x / 2d, rise * (1d - x) * (1d + x)), new Complex(0.5d, 0.5d * slope * x));
            },
            (conditions, frame, span) => new CurveFit.Primitive(CurvePrimitive.ParabolaFromVertex)
                .Single(conditions, [frame.PointAt(Foot.Real * span, 0d), frame.PointAt(0d, rise * span), frame.PointAt(-Foot.Real * span, 0d)]),
            (first, last) => Length(1d - first) - Length(1d - last)));
    }

    public static ArchProfile Ellipse(double rise) {
        IO<Curve> Form(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => new CurveForm.EllipticArc(Foot.Real * span, rise * span, new Interval(0d, double.Pi)).Single(conditions, frame);

        (Complex Point, Complex Tangent) At(double along) {
            (double sine, double cosine) = double.SinCosPi(along / 2d);
            return (new(Foot.Real * cosine, rise * sine), new Complex(-Foot.Real * sine, rise * cosine) * (double.Pi / 2d));
        }

        return new(rise is 0.5 ? new ProfileLine.Traced(double.Pi / 4d, At, Form) : ProfileLine.Traced.Measured(At, Form));
    }
}
