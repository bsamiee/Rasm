using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record ProfileLine {
    public abstract double Length { get; }

    public virtual Seq<CircularArc> Arcs => [];

    public abstract IO<Shapes<Curve>> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span);

    // --- [PLACES]

    private protected abstract Complex Left(double share);

    private protected abstract Complex LeftHeading(double share);

    public Complex At(double along) => along > 1d ? -Complex.Conjugate(Left(2d - along)) : Left(along);

    public Complex Outward(double along) => Complex.ImaginaryOne * (along > 1d ? Complex.Conjugate(LeftHeading(2d - along)) : LeftHeading(along));

    public Seq<Complex> Sampled(double from = 0d, double to = 2d)
        => toSeq(Generate.LinearSpaced(int.Max(2, (int)double.Ceiling((to - from) * 72d)) + 1, from, to)).Map(At).Strict();

    // --- [CASES]

    public sealed record Struck(ArcChain Half) : ProfileLine {
        public override double Length => Half.Length;

        public override Seq<CircularArc> Arcs => Half.Arcs;

        public Fin<ArcChain> Whole { get; } = Half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Bind(mirror => Half.Joined(mirror.Reversed()));

        private protected override Complex Left(double share) => Half.At(share);

        private protected override Complex LeftHeading(double share) => Half.Tangent(share);

        public override IO<Shapes<Curve>> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => IO.lift(Whole).Bind(whole => new CurveForm.Arcs(whole) { Scale = span }.Run(conditions, frame));
    }

    public sealed record Traced(Func<double, Complex> Point, Func<double, Complex> Rate, Func<Conditions, Rhino.Geometry.Plane, double, IO<Shapes<Curve>>> Form) : ProfileLine {
        private readonly (double Length, IInterpolation Reached) _rectified = Rectified(Rate);

        public override double Length => _rectified.Length;

        private protected override Complex Left(double share) => Point(_rectified.Reached.Interpolate(share * Length));

        private protected override Complex LeftHeading(double share) => Complex.FromPolarCoordinates(1d, Rate(_rectified.Reached.Interpolate(share * Length)).Phase);

        public override IO<Shapes<Curve>> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span) => Form(conditions, frame, span);

        private static (double Length, IInterpolation Reached) Rectified(Func<double, Complex> rate) {
            Seq<double> at = toSeq(Generate.LinearSpaced(33, 0d, 1d));
            Seq<double> reached = at.Zip(at.Tail).Scan(0d, (length, panel) => length + Integrate.GaussKronrod(t => Complex.Abs(rate(t)), panel.First, panel.Second)).Strict();
            return (reached[^1], CubicSpline.InterpolatePchipSorted([.. reached], [.. at]));
        }
    }
}

internal sealed record ArchProfile(ProfileLine Line) {
    internal const double Tolerance = 1e-9;

    public ProfileLine Bedding { get; init; } = Line;

    public Option<PlanarCircle> Wheel { get; init; }

    public Seq<CircularArc> Arcs => Bedding.Arcs;

    public double Rise => Line.At(1d).Imaginary;

    public bool Foiled => !ReferenceEquals(Line, Bedding);

    public bool Pointed => double.Abs(Bedding.Outward(1d).Real) > Tolerance;

    public double Thickest => 0.98 * Arcs.Filter(static arc => arc.Sweep > 0d).Map(static arc => arc.Circle.Radius).Min(double.PositiveInfinity);

    public static ArchProfile Of(Seq<ArcTurn> line) => new(Chained(line));

    public static ArchProfile Of(Seq<ArcTurn> line, Seq<ArcTurn> bedding, Option<PlanarCircle> wheel = default) => new(Chained(line)) { Bedding = Chained(bedding), Wheel = wheel };

    private static ProfileLine.Struck Chained(Seq<ArcTurn> turns) => new(ArcChain.About(Strokes.Foot, turns, Tolerance).ThrowIfFail());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Strokes {

    // --- [POINTS]

    public static Complex Foot { get; } = new(-0.5, 0d);

    public static Complex Apex(Complex center, double radius) => new(0d, center.Imaginary + double.Sqrt(radius * radius - center.Real * center.Real));

    private static Complex Beyond(Complex center, Complex through, double radius) => center + (center - through) * (radius / Complex.Abs(center - through));

    // --- [ARCS]

    public static Seq<ArcTurn> Centered(double offset, double rise) => [new ArcTurn.To(new(offset, (rise * rise - 0.25 - offset) / (2d * rise)), new(0d, rise))];

    public static Seq<ArcTurn> Gothic(double rise) => Centered(rise * rise - 0.25, rise);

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

    public static Seq<ArcTurn> FourCentered(double rise) {
        double offset = 2d * rise * rise - 0.5;
        return Haunched(Foot / 2d, new(0.25, double.Tan(double.Acos(0.5 / double.Hypot(offset, 2d * rise)) - double.Atan2(2d * rise, offset)) / 2d));
    }

    public static Seq<ArcTurn> FiveCentered(double rise) {
        (double foot, double middle, double crown) = (2d * rise * rise, (0.5 + rise) / 2d, 0.25 / rise);
        (PlanarCircle springing, PlanarCircle top) = (new(foot - 0.5, middle - foot), new(new(0d, rise - crown), crown - middle));
        return toSeq(springing.Crossings(top, springing.Radius * 1e-9).OrderByDescending(static center => center.Imaginary)).Head.Match(
            Some: center => [
                new ArcTurn.To(springing.Center, Beyond(springing.Center, center, foot)),
                new ArcTurn.To(center, Beyond(center, top.Center, middle)),
                new ArcTurn.To(top.Center, new(0d, rise)),
            ],
            None: static () => Centered(0d, 0.5));
    }

    // --- [FOILS]

    public static ArchProfile QuarterFoils(ArchCrown crown) {
        Complex turn = new(-0.25, 0.25);
        Complex center = new(crown.Center / 2d, 0.25);
        Complex apex = Apex(center, Complex.Abs(turn - center));
        return ArchProfile.Of([new ArcTurn.To(Foot / 2d, turn), new ArcTurn.To(center, apex)], Gothic(apex.Imaginary));
    }

    public static ArchProfile Foils(ArchCrown crown, int lobes, Func<Seq<Complex>, Complex> crowned, double below = 0d) {
        int divisions = lobes - 1;
        double step = (crown.Sweep + below) / divisions;
        double chord = 2d * double.Sin(step / 2d);
        double enclosing = 0.5 / double.Cos(below);
        PlanarCircle wheel = new(new(crown.Center * enclosing / (1d - crown.Center + chord), enclosing * double.Sin(below)), enclosing / (1d - crown.Center + chord));
        Seq<Complex> centers = toSeq(Range(0, lobes)).Map(lobe => wheel.Center + Complex.FromPolarCoordinates(wheel.Radius, double.Pi + below - step * lobe)).Strict();
        double reach = chord * wheel.Radius;
        Complex top = crowned(centers);
        return ArchProfile.Of(
            toSeq(Range(0, lobes / 2)).Map(static pair => 2 * pair).Map(ArcTurn (at) => new ArcTurn.To(centers[at], at + 1 == divisions ? Apex(centers[at], reach) : centers[at + 1]) { Sense = -1 })
                + (int.IsEvenInteger(divisions) ? Seq<ArcTurn>(new ArcTurn.To(top, Apex(top, Complex.Abs(centers[^2] - top)))) : []),
            crown == ArchCrown.Pointed ? Gothic(double.Sqrt(0.25 + wheel.Center.Real)) : Centered(0d, wheel.Center.Imaginary + enclosing),
            Some(wheel));
    }

    // --- [CURVES]

    public static ArchProfile Level { get; } = new(new ProfileLine.Traced(
        static t => Foot * (1d - t),
        static _ => -Foot,
        static (conditions, frame, span) => new CurveFit.Polygonal().Run(conditions, Feet(frame, span))));

    public static double LightestChain { get; } = Hung(Brent.FindRoot(static half => half * double.Tanh(half) - 1d, 1d, 2d));

    private static double Hung(double half) => (double.Cosh(half) - 1d) / (2d * half);

    public static ArchProfile Catenary(double rise) {
        double hung = 0.5 / Brent.FindRootExpand(half => Hung(half) - rise, 1e-6, 1d, accuracy: 1e-12);
        return new(new ProfileLine.Traced(
            t => new((t - 1d) / 2d, rise - hung * (double.Cosh((t - 1d) / (2d * hung)) - 1d)),
            t => new(0.5, double.Sinh((1d - t) / (2d * hung)) / 2d),
            (conditions, frame, span) => new CurveFit.Catenary(frame.YAxis, new CatenaryShape.Through(frame.PointAt(0d, rise * span))).Run(conditions, Feet(frame, span))));
    }

    public static ArchProfile Parabola(double rise)
        => new(new ProfileLine.Traced(
            t => new((t - 1d) / 2d, rise * t * (2d - t)),
            t => new(0.5, 2d * rise * (1d - t)),
            (conditions, frame, span) => new CurveFit.Parabola(ParabolaPoint.Vertex).Run(conditions, [frame.PointAt(-span / 2d, 0d), frame.PointAt(0d, rise * span), frame.PointAt(span / 2d, 0d)])));

    public static ArchProfile Ellipse(double rise)
        => new(new ProfileLine.Traced(
            t => new(-double.CosPi(t / 2d) / 2d, rise * double.SinPi(t / 2d)),
            t => new Complex(double.SinPi(t / 2d) / 2d, rise * double.CosPi(t / 2d)) * (double.Pi / 2d),
            (conditions, frame, span) => new CurveForm.Elliptic(-span / 2d, rise * span) { Angles = new Interval(0d, double.Pi) }.Run(conditions, frame)));

    private static Seq<Point3d> Feet(Rhino.Geometry.Plane frame, double span) => [frame.PointAt(-span / 2d, 0d), frame.PointAt(span / 2d, 0d)];
}
