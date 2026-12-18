using System.Numerics;
using System.Runtime.CompilerServices;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record ProfileLine {
    public abstract double Length { get; }

    public virtual Seq<CircularArc> Arcs => [];

    public virtual Seq<double> Stations => [];

    public abstract IO<Curve> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span);

    // --- [PLACES]

    private protected abstract (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share);

    public (Complex Point, Complex Outward, Option<int> Arc) Bed(double along) {
        bool left = along <= 1d;
        (Complex point, Complex tangent, Option<int> arc) = HalfAt(left ? along : 2d - along);
        return (left ? point : -Complex.Conjugate(point), Complex.ImaginaryOne * (left ? tangent : Complex.Conjugate(tangent)), arc);
    }

    public Complex At(double along) => Bed(along).Point;

    public Complex Outward(double along) => Bed(along).Outward;

    public static Seq<double> Sampling(double from, double to, params Seq<ProfileLine> profiles) {
        int count = int.Max(2, (int)double.Ceiling(double.Abs(to - from) * 72d)) + 1;
        double direction = double.CopySign(1d, to - from);
        Seq<double> stations = profiles.Bind(static profile => {
            Seq<double> cuts = profile.Stations.Add(1d);
            return cuts + (0d.Cons(cuts).Zip(cuts, static (start, end) => (start + end) / 2d));
        });
        return toSeq(Generate.LinearSpaced(count, from, to)
            .Concat(stations.Add(1d).Concat(stations.Map(static station => 2d - station))
                .Where(station => direction * from < direction * station && direction * station < direction * to))
            .Distinct().OrderBy(station => direction * station)).Strict();
    }

    private static readonly ConditionalWeakTable<ProfileLine, Lazy<Seq<Complex>>> s_outlines = [];

    public Seq<Complex> Sampled(double from = 0d, double to = 2d)
        => (from, to) is (0d, 2d)
            ? s_outlines.GetValue(this, static line => new(() => Sampling(0d, 2d, line).Map(line.At).Strict())).Value
            : Sampling(from, to, this).Map(At).Strict();

    // --- [CASES]

    public sealed record Struck(ArcChain Half, Option<Complex> TangentEnd = default) : ProfileLine {
        private readonly double _straight = TangentEnd.Map(end => Complex.Abs(end - Half.End)).IfNone(0d);

        public ArcChain Half { get; } = Half;

        public Option<Complex> TangentEnd { get; } = TangentEnd;

        public override double Length => Half.Length + _straight;

        public override Seq<CircularArc> Arcs => Half.Arcs;

        public override Seq<double> Stations => Half.Stations.Map(station => station * ArcShare).Filter(static station => station < 1d);

        private double ArcShare => Half.Length / Length;

        private readonly Lazy<Option<Fin<ArcChain>>> _whole =
            new(() => TangentEnd.IsNone ? Some(Opposite(Half).Bind(Half.Joined)) : None);

        public Option<Fin<ArcChain>> Whole => _whole.Value;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            double arcShare = ArcShare;
            return (share > arcShare ? TangentEnd : None).Match<(Complex Point, Complex Tangent, Option<int> Arc)>(
                Some: end => (end + (Half.End - end) * ((1d - share) / (1d - arcShare)), (end - Half.End) / _straight, None),
                None: () => {
                    (Complex point, Complex tangent, int arc) = Half.At(share / arcShare);
                    return (point, tangent, Some(arc));
                });
        }

        public override IO<Curve> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => Whole.Match(
                Some: whole => IO.lift(whole).Bind(chain => new CurveForm.Arcs(chain) { Scale = span }.Run(conditions, frame)),
                None: () => Joined(conditions, frame, span)).Bind(static drawn => drawn.Only);

        private IO<Shapes<Curve>> Joined(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => (from near in Scopes.Acquired(new CurveForm.Arcs(Half) { Scale = span }.Run(conditions, frame)).Bind(static made => made.Only)
                from far in IO.lift(Opposite(Half)).Bind(chain => Scopes.Acquired(new CurveForm.Arcs(chain) { Scale = span }.Run(conditions, frame)))
                    .Bind(static made => made.Only)
                from crown in Scopes.Acquired(new CurveFit.Polygonal().Run(conditions, [near.PointAtEnd, far.PointAtStart])).Bind(static made => made.Only)
                from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, [near, crown, far])
                select joined).Bracket();

        private static Fin<ArcChain> Opposite(ArcChain half) => half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Map(static mirror => mirror.Reversed());
    }

    public sealed record Traced(
        double Length, Func<double, (Complex Point, Complex Tangent)> AtLength,
        Func<Conditions, Rhino.Geometry.Plane, double, IO<Shapes<Curve>>> Form) : ProfileLine {
        public override double Length { get; } = Length;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            (Complex point, Complex tangent) = AtLength(share);
            return (point, tangent / Complex.Abs(tangent), None);
        }

        public override IO<Curve> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => Form(conditions, frame, span).Bind(static drawn => drawn.Only);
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

    public double Thickest => ThickestFrom(0d);

    public double ThickestFrom(double station)
        => Bedding is ProfileLine.Struck struck
            ? 0.98 * struck.Half.Arcs.Zip(struck.Half.Stations)
                .Filter(pair => pair.First.Sweep > 0d && pair.Second * struck.Half.Length > station * struck.Length)
                .Map(static pair => pair.First.Radius).Min(double.PositiveInfinity)
            : double.PositiveInfinity;

    public static ArchProfile Of(Seq<ArcTurn> line) => new(Chained(line));

    public static ArchProfile Of(Seq<ArcTurn> line, Seq<ArcTurn> bedding, Option<PlanarCircle> wheel = default) => new(Chained(line)) { Bedding = Chained(bedding), Wheel = wheel };

    private static ProfileLine.Struck Chained(Seq<ArcTurn> turns) => new(ArcChain.About(Strokes.Foot, turns, Tolerance).ThrowIfFail());
}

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
        static (conditions, frame, span) => new CurveFit.Polygonal().Run(conditions, [frame.PointAt(Foot.Real * span, 0d), frame.PointAt(-Foot.Real * span, 0d)])));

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
                .Run(conditions, [frame.PointAt(Foot.Real * span, 0d), frame.PointAt(-Foot.Real * span, 0d)])));
    }

    public static ArchProfile Parabola(double rise) {
        double slope = 4d * rise;
        double Length(double x) => (x * double.Hypot(1d, slope * x) + double.Asinh(slope * x) / slope) / 4d;
        double length = Length(1d);
        Lazy<CubicSpline> inverse = new(() => {
            double[] parameters = Generate.LinearSpaced(33, 0d, 1d);
            return CubicSpline.InterpolatePchipSorted([.. parameters.Select(Length)], parameters);
        });
        return new(new ProfileLine.Traced(length,
            share => {
                double target = (1d - share) * length;
                double Correct(double at) => double.Clamp(at - 2d * (Length(at) - target) / double.Hypot(1d, slope * at), 0d, 1d);
                double x = share switch {
                    0d => 1d,
                    1d => 0d,
                    _ => Correct(Correct(inverse.Value.Interpolate(target))) is var estimate
                        && double.Abs(Length(estimate) - target) <= 1e-13 * length
                            ? estimate
                            : Brent.FindRoot(at => Length(at) / length - target / length, 0d, 1d, accuracy: 1e-13),
                };
                return (new Complex(-x / 2d, rise * (1d - x) * (1d + x)), new Complex(1d, slope * x));
            },
            (conditions, frame, span) => new CurveFit.Parabola(ParabolaPoint.Vertex)
                .Run(conditions, [frame.PointAt(-span / 2d, 0d), frame.PointAt(0d, rise * span), frame.PointAt(span / 2d, 0d)])));
    }

    public static ArchProfile Ellipse(double rise) {
        IO<Shapes<Curve>> Form(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => new CurveForm.Elliptic(-span / 2d, rise * span) { Angles = new Interval(0d, double.Pi) }.Run(conditions, frame);

        (Complex Point, Complex Tangent) AtParameter(double t) {
            (double sine, double cosine) = double.SinCosPi(t / 2d);
            return (new(-cosine / 2d, rise * sine), new Complex(sine / 2d, rise * cosine) * (double.Pi / 2d));
        }

        return new(rise is 0.5 ? new ProfileLine.Traced(double.Pi / 4d, AtParameter, Form) : ArcLength());

        ProfileLine.Traced ArcLength() {
            double Speed(double t) => Complex.Abs(AtParameter(t).Tangent);
            double[] at = Generate.LinearSpaced(33, 0d, 1d);
            double[] reached = [.. toSeq(at).Zip(toSeq(at).Tail).Scan(0d, (length, panel) =>
                length + Integrate.GaussKronrod(Speed, panel.First, panel.Second))];
            double total = reached[^1];
            CubicSpline station = CubicSpline.InterpolatePchipSorted(reached, at);
            return new(total, share => {
                double target = double.Clamp(share, 0d, 1d) * total;
                int located = System.Array.BinarySearch(reached, target);
                return AtParameter(located >= 0 ? at[located] : Between(~located, target));
            }, Form);

            double Between(int high, double target) {
                double first = at[high - 1];
                double last = at[high];
                double wanted = target - reached[high - 1];
                double Corrected(double guess) => double.Clamp(guess - (Integrate.GaussKronrod(Speed, first, guess) - wanted) / Speed(guess), first, last);
                return Corrected(Corrected(station.Interpolate(target)));
            }
        }
    }
}
