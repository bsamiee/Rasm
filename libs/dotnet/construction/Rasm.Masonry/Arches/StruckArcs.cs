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
            ], Tolerance).ThrowIfFail()))
            : new ArchProfile(new ProfileLine.Struck(ArcChain.Validated([haunch], Tolerance).ThrowIfFail(), Some(apex)));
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
