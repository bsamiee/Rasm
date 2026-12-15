using System.Numerics;
using Rasm.Geometry;

namespace Arches.Profiles;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Strokes {

    // --- [POINTS]

    public static Complex Springing { get; } = new(-0.5, 0d);

    public static Complex Apex(Complex center, double radius) => new(0d, center.Imaginary + double.Sqrt(radius * radius - center.Real * center.Real));

    // --- [TURNS]

    public static Seq<ArcTurn> Centered(double offset, double rise) => [new ArcTurn.To(new(offset, (rise * rise - 0.25 - offset) / (2d * rise)), new(0d, rise))];

    public static Seq<ArcTurn> Gothic(double rise) => Centered(rise * rise - 0.25, rise);

    public static Seq<ArcTurn> Ogee(double rise, double haunch) {
        Complex center = Springing + haunch;
        Complex joint = Springing + haunch * new Complex(0.5, rise) / (0.25 + rise * rise);
        return [new ArcTurn.To(center, joint), new ArcTurn.To(center + (joint - center) * (0.25 + rise * rise) / haunch, new(0d, rise))];
    }

    public static Seq<ArcTurn> Haunched(Complex haunch, Complex crown) {
        Complex joint = haunch + (haunch - crown) * (Complex.Abs(Springing - haunch) / Complex.Abs(haunch - crown));
        return [new ArcTurn.To(haunch, joint), new ArcTurn.To(crown, Apex(crown, Complex.Abs(joint - crown)))];
    }

    public static Seq<ArcTurn> ThreeCentered(double rise) {
        double ratio = 2d * rise;
        double diagonal = double.Hypot(1d, ratio);
        double radius = rise / 2d * diagonal * (1d + ratio / (diagonal + 1d));
        return Haunched(new(radius - 0.5, 0d), new(0d, (radius - 0.5) / ratio));
    }

    public static Seq<ArcTurn> FourCentered(double rise) {
        double offset = 2d * rise * rise - 0.5;
        return Haunched(new(-0.25, 0d), new(0.25, double.Tan(double.Acos(0.5 / double.Hypot(offset, 2d * rise)) - double.Atan2(2d * rise, offset)) / 2d));
    }

    // --- [FOILS]

    public static (Seq<ArcTurn> Line, Seq<ArcTurn> Enclosure) QuarterFoils(ArchCrown crown) {
        Complex joint = new(-0.25, 0.25);
        Complex center = new(crown.Center / 2d, 0.25);
        Complex apex = Apex(center, Complex.Abs(joint - center));
        return ([new ArcTurn.To(new(-0.25, 0d), joint), new ArcTurn.To(center, apex)], Gothic(apex.Imaginary));
    }

    public static (Seq<ArcTurn> Line, Seq<ArcTurn> Enclosure) Foils(ArchCrown crown, int lobes, Func<Seq<Complex>, Complex> crowned) {
        int divisions = lobes - 1;
        double step = crown.Sweep / divisions;
        double radius = 0.5 / (1d - crown.Center + 2d * double.Sin(step / 2d));
        Complex center = crown.Center * radius;
        Seq<Complex> guide = toSeq(Range(0, lobes)).Map(at => center + Complex.FromPolarCoordinates(radius, double.Pi - step * at)).Strict();
        Complex top = crowned(guide);
        return (
            toSeq(Range(0, divisions / 2, 2))
                .Bind(at => Seq<ArcTurn>(
                    new ArcTurn.To(guide[at], center + Complex.FromPolarCoordinates(center.Real + 0.5, double.Pi - step * at)),
                    new ArcTurn.To(guide[at], guide[at + 1])))
                .Add(new ArcTurn.To(top, Apex(top, Complex.Abs(guide[^2] - top)))),
            Gothic(double.Sqrt(0.25 + center.Real)));
    }
}
