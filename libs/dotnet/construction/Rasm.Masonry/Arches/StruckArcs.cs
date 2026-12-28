using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using static Rasm.Masonry.Arches.ArchProfile;

namespace Rasm.Masonry.Arches;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StruckArcs {

    // --- [POINTS]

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

    public static ArchProfile FourCentered(double rise, double haunch, double plumb) {
        Complex foot = Foot + haunch;
        Complex apex = new(0d, rise);
        double reach = plumb - foot.Real;
        double level = double.Sqrt(haunch * haunch + reach * reach - plumb * plumb);
        double slope = rise / haunch;
        double steep = (slope - 1d) * (slope + 1d);
        double intercept = (rise - level) * (rise + level) / (2d * haunch);
        double root = double.Sqrt(double.Max(0d, intercept * intercept + reach * reach * steep));
        Option<double> depth = (intercept, slope) switch {
            ( > 0d, _) => Some((reach - intercept) * (reach + intercept) / (root + slope * intercept)),
            (_, > 1d) => Some((root - slope * intercept) / steep),
            _ => None,
        };
        return new ArchProfile(depth.Map(static below => double.Max(0d, below)).Match(Some: Turned, None: Level));

        ProfileLine.Struck Turned(double below) {
            Complex crown = new(plumb, -below);
            Complex joint = Beyond(foot, crown, haunch);
            return new(ArcChain.Validated(Seq(Spring(joint),
                    new CircularArc(crown, joint, -2d * double.Asin(Complex.Abs(apex - joint) / (2d * Complex.Abs(joint - crown)))))
                .Filter(static arc => arc.Length > Tolerance).Strict(), Tolerance).ThrowIfFail());
        }

        ProfileLine.Struck Level() {
            Complex joint = new(foot.Real, haunch);
            return new(ArcChain.Validated([Spring(joint)], Tolerance).ThrowIfFail(), Some(apex).Filter(at => Complex.Abs(at - joint) > Tolerance));
        }

        CircularArc Spring(Complex joint) => new(foot, Foot, (joint - foot).Phase - double.Pi);
    }

    public static Seq<ArcTurn> OnCircle(double rise) {
        double sine = (double.Sqrt(0.75) - rise) * (double.Sqrt(0.75) + rise) / rise;
        Complex center = new(double.Sqrt(double.Max(0d, (1d - sine) * (1d + sine))) / 2d, -sine / 2d);
        return [new ArcTurn.To(Complex.Zero, -center), new ArcTurn.To(center, new(0d, rise))];
    }

    public static Seq<ArcTurn> Raised(double rise, double haunch) {
        Complex far = Foot + haunch;
        Complex crown = new(0d, (rise + Foot.Real) * (far.Real + haunch - rise) / (2d * (haunch - rise)));
        return [new ArcTurn.To(far, far + (crown - far) * (haunch / Complex.Abs(crown - far))), new ArcTurn.To(crown, new(0d, rise))];
    }

    public static Seq<ArcTurn> SixCentered() {
        (Complex shoulder, Complex seat) = Coving;
        Complex far = shoulder + 2d * (shoulder - seat);
        return Coved().Add(new ArcTurn.To(far, Apex(far, Complex.Abs(seat - far))));
    }

    public static Seq<ArcTurn> FiveCentered(double rise) {
        double width = -Foot.Real;
        return rise.AlmostEqualRelative(width, Tolerance) ? Centered(0d, width) : TangentArcs(width - rise);

        Seq<ArcTurn> TangentArcs(double difference) {
            double sum = width + rise;
            Complex spring = -sum / width;
            Complex top = new(0d, -sum / rise);
            PlanarCircle springing = new(spring, (width + 2d * rise) / (2d * width));
            PlanarCircle crowning = new(top, (2d * width + rise) / (2d * rise));
            Complex center = springing.Crossings(crowning, Tolerance).MaxBy(static at => at.Imaginary);
            return [
                new ArcTurn.To(spring * difference, Beyond(spring, center, rise * (rise / width) / difference) * difference),
                new ArcTurn.To(center * difference, Beyond(center, top, sum / (2d * difference)) * difference),
                new ArcTurn.To(top * difference, new(0d, rise)),
            ];
        }
    }

    public static Seq<ArcTurn> Hollow(double rise) {
        double square = 0.25 + rise * rise;
        return [new ArcTurn.To(rise > 0.5 ? new(-square, rise) : new(Foot.Real, square / (2d * rise)), new(0d, rise))];
    }

    // --- [KALIL]

    private const double Kluk = 0.01;

    private static (Complex Shoulder, Complex Seat) Coving {
        get {
            double diagonal = double.Sqrt(0.5) / 2d;
            double reach = 1d - diagonal;
            return (new(0d, -diagonal), new(-0.25, double.Sqrt((reach - 0.25) * (reach + 0.25)) - diagonal));
        }
    }

    private static Seq<ArcTurn> Coved() {
        (Complex shoulder, Complex seat) = Coving;
        double haunch = 0.5 + shoulder.Imaginary;
        Complex foot = Foot + haunch;
        return [new ArcTurn.To(foot, Beyond(foot, shoulder, haunch)), new ArcTurn.To(shoulder, seat)];
    }

    public static ArchProfile Kalil(double rise) {
        Complex ledge = new(-0.25, 0.25);
        return Of(Coved() + Seq<ArcTurn>(Straight(Coving.Seat, ledge), new ArcTurn.To(new(0d, (rise * rise - 0.125) / (2d * rise - 0.5)), new(0d, rise)))) with {
            Enclosing = FourCentered(rise, 0.5 + Coving.Shoulder.Imaginary, plumb: 0d).Line,
        };
    }

    public static ArchProfile KalilAzari() {
        Complex ledge = Foot + Kluk;
        Complex shoulder = Complex.FromPolarCoordinates(-ledge.Real, double.Pi * 2d / 3d);
        Complex seat = shoulder + Kluk * Complex.ImaginaryOne;
        return Of([Straight(Foot, ledge), new ArcTurn.To(Complex.Zero, shoulder), Straight(shoulder, seat), new ArcTurn.To(Complex.Zero, new(0d, Complex.Abs(seat)))],
            Centered(0d, 0.5));
    }

    public static ArchProfile KalilKamashi() {
        const double Haunch = 1d / 3d;
        Complex foot = Foot + Haunch;
        Complex far = new(0.5, -0.5);
        Complex shoulder = Beyond(foot, far, Haunch);
        Complex seat = Beyond(foot, far, Haunch + Kluk);
        Complex apex = Apex(far, Complex.Abs(seat - far));
        return Of([new ArcTurn.To(foot, shoulder), Straight(shoulder, seat), new ArcTurn.To(far, apex)]) with {
            Enclosing = FourCentered(apex.Imaginary, Haunch, plumb: far.Real).Line,
        };
    }

    // --- [STRAIGHT]

    public static Seq<ArcTurn> Triangular(double rise) => [Straight(Foot, new(0d, rise))];

    public static ArchProfile Shouldered(double rise) {
        (Complex corbel, Complex lintel) = (new(-0.25, 0.25), new(-0.25, rise));
        return Of(Seq<ArcTurn>(new ArcTurn.To(Foot / 2d, corbel))
            + (rise > corbel.Imaginary ? Seq(Straight(corbel, lintel)) : []) + Straight(lintel, new(0d, rise)), Centered(0d, 0.5));
    }

    private static ArcTurn Straight(Complex from, Complex to)
        => new ArcTurn.To((from + to) / 2d - Complex.ImaginaryOne * ((to - from) / Complex.Abs(to - from)) * CompassStroke.Snapped, to);

    // --- [FOILS]

    public static ArchProfile QuarterFoils(ArchCrown crown) {
        Complex turn = new(-0.25, 0.25);
        Complex center = new(crown.Center / 2d, 0.25);
        Complex apex = Apex(center, Complex.Abs(turn - center));
        return Of([new ArcTurn.To(Foot / 2d, turn), new ArcTurn.To(center, apex)], Gothic(apex.Imaginary));
    }

    public static ArchProfile Foils(ArchCrown crown, int lobes, double lift = 0d) {
        double below = double.Atan(lift);
        int divisions = lobes - 1;
        double step = (crown.Sweep + below) / divisions;
        double chord = 2d * double.Sin(step / 2d);
        double enclosing = 0.5 * double.Hypot(1d, lift);
        PlanarCircle centers = new(new(crown.Center * enclosing / (1d - crown.Center + chord), 0.5 * lift), enclosing / (1d - crown.Center + chord));
        Complex Center(int lobe) => centers.Center + Complex.FromPolarCoordinates(centers.Radius, double.Pi + below - step * lobe);
        double reach = chord * centers.Radius;
        Seq<ArcTurn> line = toSeq(Range(0, lobes / 2)).Map(static pair => 2 * pair)
            .Map(ArcTurn (at) => {
                Complex center = Center(at);
                return new ArcTurn.To(center, at + 1 == divisions ? Apex(center, reach) : Center(at + 1)) { Direction = SweepDirection.Clockwise };
            });
        Complex lastCusp = Center(divisions - 1);
        return Of(
            int.IsEvenInteger(lobes) ? line : line.Add(CrownLobe(crown == ArchCrown.Pointed ? -Complex.Conjugate(lastCusp) : Center(divisions), lastCusp)),
            crown == ArchCrown.Pointed ? Gothic(double.Sqrt(0.25 + centers.Center.Real)) : Centered(0d, centers.Center.Imaginary + enclosing),
            Some(centers));
    }

    private static ArcTurn.To CrownLobe(Complex center, Complex start) => new(center, Apex(center, Complex.Abs(start - center)));
}
