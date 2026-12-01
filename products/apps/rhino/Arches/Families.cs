using System.Numerics;
using Rasm.Rhino;
using Rasm.Rhino.Modeling.Curves;
using Rhino;
using Rhino.Geometry.Intersect;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Stroke(Complex Center, Complex End);

internal sealed record ArchArc(Complex Center, Complex Start, double Sweep) {

    // --- [GEOMETRY]

    public static Complex Springing { get; } = new(-0.5, 0d);

    public double Radius => Complex.Abs(Start - Center);

    public Complex End => Center + ((Start - Center) * Complex.FromPolarCoordinates(1d, Sweep));

    public static Complex Mirror(Complex at) => -Complex.Conjugate(at);

    public static Complex Crown(Complex center, double radius) => new(0d, center.Imaginary + double.Sqrt((radius * radius) - (center.Real * center.Real)));

    // --- [LINES]

    public static Seq<ArchArc> Struck(Complex start, Seq<Stroke> strokes) =>
        Merged(strokes.Zip(start.Cons(strokes.Map(static stroke => stroke.End)), static (stroke, point) => new ArchArc(stroke.Center, point, ((stroke.End - stroke.Center) / (point - stroke.Center)).Phase)));

    public static Seq<ArchArc> Merged(Seq<ArchArc> line) =>
        line.Tail.Fold(Seq(line[0]), static (merged, arc) => Complex.Abs(merged[^1].Center - arc.Center) <= RhinoMath.ZeroTolerance
            ? merged.Init.Add(merged[^1] with { Sweep = merged[^1].Sweep + arc.Sweep })
            : merged.Add(arc));

    // --- [OFFSETS]

    private Circle Circle => new(new Point3d(Center.Real, Center.Imaginary, 0d), Radius);

    public static Fin<Seq<ArchArc>> Offset(Seq<ArchArc> line, double distance) =>
        from springing in Fault.Unless(line[0].Clears(distance), ArchReason.RingThick, (line[0].Radius, distance))
        let arcs = (line.Filter(arc => arc.Clears(distance)).Map(arc => arc.Moved(distance)) + line[^1].Pivot(distance)).Strict()
        from joints in Products.Each(arcs.Zip(arcs.Tail), static (pair, at) => Joint(pair.First, pair.Second, at))
        select Struck(arcs[0].Start, arcs.Zip(joints.Add(Crown(arcs[^1].Center, arcs[^1].Radius)), static (arc, end) => new Stroke(arc.Center, end)));

    private bool Clears(double distance) => Radius > double.CopySign(distance, Sweep);

    private ArchArc Moved(double distance) => this with { Start = Center + ((Start - Center) * (1d - (double.CopySign(distance, Sweep) / Radius))) };

    private Seq<ArchArc> Pivot(double distance) =>
        Sweep < 0d ? [] : Struck(End + ((Center - End) * (distance / Radius)), [new(End, End + new Complex(0d, distance))]);

    private static Fin<Complex> Joint(ArchArc arc, ArchArc next, int at) =>
        Complex.Abs(arc.End - next.Start) <= RhinoMath.ZeroTolerance
            ? arc.End
            : toSeq((Intersection.CircleCircle(arc.Circle, next.Circle, out Point3d first, out Point3d second) switch {
                CircleCircleIntersection.Multiple => Seq(first, second),
                CircleCircleIntersection.Single => Seq(first),
                CircleCircleIntersection.None or CircleCircleIntersection.Overlap => Seq<Point3d>(),
            }).Map(static met => new Complex(met.X, met.Y)).OrderBy(met => Complex.Abs(met - arc.End))).Head.ToFin(Fault.Of(ArchReason.RingThick, (arc.Radius, next.Radius), at));
}

internal sealed record ArchConstruction(Interval Ratios, Func<double, Intrados> Drawn);

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchCrown {
    public static readonly ArchCrown Rounded = new(nameof(Rounded), 0d, double.Pi / 2d);
    public static readonly ArchCrown Pointed = new(nameof(Pointed), 0.5, double.Pi / 3d);

    public double Center { get; }
    public double Sweep { get; }
}

[SmartEnum]
internal sealed partial class ArchFamily {
    public static readonly ArchFamily Circular = new("CircularArch");
    public static readonly ArchFamily Horseshoe = new("HorseshoeArch");
    public static readonly ArchFamily Gothic = new("GothicArch");
    public static readonly ArchFamily Ogee = new("OgeeArch");
    public static readonly ArchFamily ThreeCentered = new("ThreeCenteredArch");
    public static readonly ArchFamily FourCentered = new("FourCenteredArch");
    public static readonly ArchFamily Multifoil = new("MultifoilArch");
    public static readonly ArchFamily Conic = new("ConicArch");

    public string Command { get; }

    public Seq<Arch> Choices => toSeq(Arch.Items).Filter(arch => arch.Family == this);
}

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class Arch {

    // --- [PROPORTIONS]

    private static readonly double EquilateralRise = double.Sqrt(3d) / 2d;
    private static readonly double OgeeRise = (1d + double.Sqrt(2d)) / 2d;
    private static readonly ArchConstruction TurnedHaunches = Fixed(Haunched(new(0.5 - double.Sqrt(0.5), 0d), new(0.5, -double.Sqrt(0.5))));
    private static readonly IterableNE<ArchCrown> EitherCrown = IterableNE.create(ArchCrown.Rounded, ArchCrown.Pointed);

    // --- [ARCHES]

    public static readonly Arch Semicircular = new(nameof(Semicircular), "Semicircular", "Semicircular arch: half circle on the span", ArchFamily.Circular, ArchCrown.Rounded, Fixed([Centered(0d, 0.5)]));
    public static readonly Arch Segmental = new(nameof(Segmental), "Segmental", "Segmental arch: circle segment rising less than half the span", ArchFamily.Circular, ArchCrown.Rounded,
        Rising(0d, 0.5, static rise => [Centered(0d, rise)]));
    public static readonly Arch Rounded = new(nameof(Rounded), "Rounded", "Horseshoe arch: circle arc reaching wider than the span", ArchFamily.Horseshoe, ArchCrown.Rounded,
        Rising(0.5, double.PositiveInfinity, static rise => [Centered(0d, rise)]));
    public static readonly Arch PointedHorseshoe = new("Pointed", "Pointed", "Pointed horseshoe arch: two arcs reaching wider than the span and meeting in a point", ArchFamily.Horseshoe, ArchCrown.Pointed,
        Rising(double.Sqrt(5d / 12d), double.PositiveInfinity, static rise => [Centered(1d / 6d, rise)]));
    public static readonly Arch Equilateral = new(nameof(Equilateral), "Equilateral", "Equilateral arch: two arcs with radius equal to the span", ArchFamily.Gothic, ArchCrown.Pointed, Fixed([Gothic(EquilateralRise)]));
    public static readonly Arch Lancet = new(nameof(Lancet), "Lancet", "Lancet arch: pointed arch with radius longer than the span", ArchFamily.Gothic, ArchCrown.Pointed,
        Rising(EquilateralRise, double.PositiveInfinity, static rise => [Gothic(rise)]));
    public static readonly Arch Drop = new(nameof(Drop), "Drop", "Drop arch: pointed arch with radius shorter than the span", ArchFamily.Gothic, ArchCrown.Pointed, Rising(0.5, EquilateralRise, static rise => [Gothic(rise)]));
    public static readonly Arch ThreeCenteredOgee = new(nameof(ThreeCenteredOgee), "Three-Centered Ogee", "Three-centered ogee arch: semicircle haunches reversing into concave arcs meeting in a point",
        ArchFamily.Ogee, ArchCrown.Pointed, Rising(0.5, OgeeRise, static rise => Ogee(rise, 1d / 2d)));
    public static readonly Arch ReverseOgee = new(nameof(ReverseOgee), "Reverse Ogee", "Reverse ogee arch: concave then convex arcs meeting in a rounded crown at a chosen rise below half the span",
        ArchFamily.Ogee, ArchCrown.Rounded, Rising(0d, 0.5, static rise => [
            new(new(-0.5, (rise / 4d) + (1d / (16d * rise))), new(-0.25, rise / 2d)),
            new(new(0d, (3d * rise / 4d) - (1d / (16d * rise))), new(0d, rise))]));
    public static readonly Arch Tented = new(nameof(Tented), "Tented", "Tented arch: four concave arcs rising to a point", ArchFamily.Ogee, ArchCrown.Pointed, Fixed([
        new(new(-0.75, EquilateralRise / 2d), new(-0.25, EquilateralRise / 2d)),
        new(new(-0.5, EquilateralRise), new(0d, EquilateralRise))]));
    public static readonly Arch FourCenteredOgee = new(nameof(FourCenteredOgee), "Four-Centered Ogee", "Four-centered ogee arch: haunch arcs of a third of the span reversing into concave arcs meeting in a point",
        ArchFamily.Ogee, ArchCrown.Pointed, Rising(0.5, OgeeRise, static rise => Ogee(rise, 1d / 3d)));
    public static readonly Arch BasketHandle = new(nameof(BasketHandle), "Basket Handle", "Basket-handle arch: three 60° arcs rising about a third of the span", ArchFamily.ThreeCentered, ArchCrown.Rounded,
        Fixed(Haunched(new(-0.25, 0d), new(0d, -EquilateralRise / 2d))));
    public static readonly Arch Depressed = new(nameof(Depressed), "Depressed", "Depressed three-centered arch: three arcs at a chosen rise below half the span", ArchFamily.ThreeCentered, ArchCrown.Rounded,
        Rising(0d, 0.5, ThreeCentered));
    public static readonly Arch Tudor = new(nameof(Tudor), "Tudor", "Tudor arch: four arcs, quarter-span haunches turning into a flat pointed crown at a chosen rise up to the Persian rise",
        ArchFamily.FourCentered, ArchCrown.Pointed, Rising(0.25, TurnedHaunches.Ratios.T1, FourCentered));
    public static readonly Arch Persian = new(nameof(Persian), "Persian", "Persian arch: four arcs, haunches turning 45° into a pointed crown rising just under half the span", ArchFamily.FourCentered, ArchCrown.Pointed, TurnedHaunches);
    public static readonly Arch Keel = new(nameof(Keel), "Keel", "Keel arch: flared springing and convex arcs meeting in a point", ArchFamily.FourCentered, ArchCrown.Pointed, Fixed([
        new(new(-0.5, 0.25), new(-0.25, 0.25)),
        new(new(0.25, 0.25), ArchArc.Crown(new(0.25, 0.25), 0.5))]));
    public static readonly Arch Cinquefoil = new(nameof(Cinquefoil), "Cinquefoil", "Cinquefoil arch: five lobes", ArchFamily.Multifoil, EitherCrown, IterableNE.create(5),
        static choice => Foils(choice, pointed: choice.Crown == ArchCrown.Pointed));
    public static readonly Arch Trefoil = new(nameof(Trefoil), "Trefoil", "Trefoil arch: three lobes", ArchFamily.Multifoil, EitherCrown, IterableNE.create(3), QuarterFoils);
    public static readonly Arch Multifoil = new(nameof(Multifoil), "Multifoil", "Multifoil arch: an odd number of lobes keying a lobe at the crown", ArchFamily.Multifoil, EitherCrown, IterableNE.create(7, 9, 11, 13, 15, 17),
        static choice => Foils(choice, pointed: false));
    public static readonly Arch Parabolic = new(nameof(Parabolic), "Parabolic", "Parabolic arch: parabola at a chosen rise", ArchFamily.Conic, ArchCrown.Rounded, new ArchConstruction(new Interval(0d, double.PositiveInfinity), static rise =>
        new Intrados.Conic(frame => Products.Of(() => NurbsCurve.CreateParabolaFromVertex(frame.At(new(0d, rise)), frame.At(ArchArc.Springing), frame.At(-ArchArc.Springing))))));
    public static readonly Arch Elliptical = new(nameof(Elliptical), "Elliptical", "Elliptical arch: half ellipse at a chosen rise", ArchFamily.Conic, ArchCrown.Rounded, new ArchConstruction(new Interval(0d, double.PositiveInfinity), static rise =>
        new Intrados.Conic(frame => new Ellipse(frame.At(Complex.Zero), frame.At(ArchArc.Springing), frame.At(new(0d, rise))).ToNurbs(new Interval(0d, double.Pi)))));

    private Arch(string key, string caption, string help, ArchFamily family, ArchCrown crown, ArchConstruction construction)
        : this(key, caption, help, family, IterableNE.create(crown), IterableNE.create(1), _ => construction) { }

    public string Caption { get; }
    public string Help { get; }
    public ArchFamily Family { get; }
    public IterableNE<ArchCrown> Crowns { get; }
    public IterableNE<int> Lobes { get; }

    [UseDelegateFromConstructor]
    public partial ArchConstruction Construction(ArchChoice choice);

    // --- [STROKES]

    private static ArchConstruction Fixed(Seq<Stroke> strokes) => Fixed(Drawn(strokes));

    private static ArchConstruction Fixed(Intrados.Struck line) => line.Arcs[^1].End.Imaginary switch { var rise => new(new Interval(rise, rise), _ => line) };

    private static ArchConstruction Rising(double least, double most, Func<double, Seq<Stroke>> strokes) => new(new Interval(least, most), rise => Drawn(strokes(rise)));

    private static Intrados.Struck Drawn(Seq<Stroke> strokes) => ArchArc.Struck(ArchArc.Springing, strokes) switch { var arcs => new(arcs, arcs) };

    private static Stroke Centered(double offset, double rise) => new(new(offset, ((rise * rise) - 0.25 - offset) / (2d * rise)), new(0d, rise));

    private static Stroke Gothic(double rise) => Centered((rise * rise) - 0.25, rise);

    private static Seq<Stroke> Ogee(double rise, double haunch) {
        Complex center = ArchArc.Springing + haunch;
        Complex turn = haunch * new Complex(0.5, rise) / (0.25 + (rise * rise));
        Complex joint = ArchArc.Springing + turn;
        return [new(center, joint), new(center + ((joint - center) * (0.25 + (rise * rise)) / haunch), new(0d, rise))];
    }

    private static Seq<Stroke> Haunched(Complex haunch, Complex crown) {
        Complex joint = haunch + ((haunch - crown) * (Complex.Abs(ArchArc.Springing - haunch) / Complex.Abs(haunch - crown)));
        return [new(haunch, joint), new(crown, ArchArc.Crown(crown, Complex.Abs(joint - crown)))];
    }

    private static Seq<Stroke> ThreeCentered(double rise) {
        double ratio = 2d * rise;
        double diagonal = double.Hypot(1d, ratio);
        double radius = rise / 2d * diagonal * (1d + (ratio / (diagonal + 1d)));
        return Haunched(new(radius - 0.5, 0d), new(0d, (radius - 0.5) / ratio));
    }

    private static Seq<Stroke> FourCentered(double rise) {
        double offset = (2d * rise * rise) - 0.5;
        double square = (16d * rise * rise) - 1d;
        double linear = 8d * offset * rise;
        return Haunched(new(-0.25, 0d), new(0.25, (linear - double.Sqrt((linear * linear) - (4d * square * ((offset * offset) - 0.25)))) / (2d * square)));
    }

    private static ArchConstruction QuarterFoils(ArchChoice choice) {
        Complex joint = new(-0.25, 0.25);
        Complex crown = new(choice.Crown.Center / 2d, 0.25);
        Complex apex = ArchArc.Crown(crown, Complex.Abs(joint - crown));
        return Foiled([new(new(-0.25, 0d), joint), new(crown, apex)], apex.Imaginary);
    }

    private static ArchConstruction Foils(ArchChoice choice, bool pointed) {
        int divisions = choice.Lobes - 1;
        double step = choice.Crown.Sweep / divisions;
        double radius = 0.5 / (1d - choice.Crown.Center + (2d * double.Sin(step / 2d)));
        Complex center = choice.Crown.Center * radius;
        Seq<Complex> guide = toSeq(Range(0, choice.Lobes)).Map(at => center + Complex.FromPolarCoordinates(radius, double.Pi - (step * at))).Strict();
        Complex cusp = guide[divisions - 1];
        Complex crown = pointed ? ArchArc.Mirror(cusp) : guide[divisions];
        Seq<Stroke> lobes = toSeq(Range(0, divisions / 2, 2)).Bind(at => Seq(
            new Stroke(guide[at], center + Complex.FromPolarCoordinates(center.Real + 0.5, double.Pi - (step * at))),
            new Stroke(guide[at], guide[at + 1])));
        return Foiled(lobes.Add(new(crown, ArchArc.Crown(crown, Complex.Abs(cusp - crown)))), double.Sqrt(0.25 + center.Real));
    }

    private static ArchConstruction Foiled(Seq<Stroke> strokes, double enclosure) =>
        Fixed(Drawn(strokes) with { Enclosure = ArchArc.Struck(ArchArc.Springing, [Gothic(enclosure)]) });
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchChoice {
    public Arch Arch { get; }
    public ArchCrown Crown { get; }
    public int Lobes { get; }

    public ArchConstruction Construction => Arch.Construction(this);

    public static ArchChoice First(Arch arch) => new(arch, arch.Crowns.Head, arch.Lobes.Head);

    public static Fin<ArchChoice> Validated(Arch arch, ArchCrown crown, int lobes) =>
        TryCreate(arch, crown, lobes, out ArchChoice? choice, out Fault<ArchReason>? fault) ? choice : fault;

    public ArchChoice Turned(int notches) {
        Seq<int> counts = toSeq(Arch.Lobes);
        return new(Arch, Crown, counts[int.Clamp(counts.TakeWhile(count => count != Lobes).Count + notches, 0, counts.Count - 1)]);
    }

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Arch arch, ref ArchCrown crown, ref int lobes) {
        (ArchCrown shape, int count) = (crown, lobes);
        validationError = !toSeq(arch.Crowns).Exists(held => held == shape) ? Fault.Of(ArchReason.CrownOutside, (arch, shape))
            : !toSeq(arch.Lobes).Exists(held => held == count) ? Fault.Of(ArchReason.LobesOutside, (arch, count))
            : null;
    }
}
