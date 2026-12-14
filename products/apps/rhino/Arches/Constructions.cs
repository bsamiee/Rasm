using System.Numerics;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Stroke(Complex Center, Complex End);

internal sealed record ArchArc(Complex Center, Complex Start, double Sweep) {

    // --- [GEOMETRY]

    public static Complex Springing { get; } = new(-0.5, 0d);

    public double Radius => Complex.Abs(Start - Center);

    public Complex End => Turned(Sweep);

    public Complex Middle => Turned(Sweep / 2d);

    public ArchArc Mirrored => new(Mirror(Center), Mirror(End), Sweep);

    public static Complex Mirror(Complex at) => -Complex.Conjugate(at);

    public static Complex Crown(Complex center, double radius) => new(0d, center.Imaginary + double.Sqrt((radius * radius) - (center.Real * center.Real)));

    private Complex Turned(double angle) => Center + ((Start - Center) * Complex.FromPolarCoordinates(1d, angle));

    // --- [LINES]

    public static Seq<ArchArc> Struck(Complex start, Seq<Stroke> strokes)
        => Merged(strokes.Zip(start.Cons(strokes.Map(static stroke => stroke.End)), static (stroke, point) => new ArchArc(stroke.Center, point, ((stroke.End - stroke.Center) / (point - stroke.Center)).Phase)));

    public static Seq<ArchArc> Merged(Seq<ArchArc> line)
        => line.Tail.Fold(Seq(line[0]), static (merged, arc) => merged[^1] switch {
            var previous when Complex.Abs(previous.Center - arc.Center) <= RhinoMath.ZeroTolerance
                => merged.Init.Add(previous with { Sweep = previous.Sweep + arc.Sweep }),
            _ => merged.Add(arc),
        });

    // --- [OFFSETS]

    public static Fin<Seq<ArchArc>> Offset(Seq<ArchArc> line, double distance)
        => from springing in Fault.Unless(line[0].Clears(distance), ArchReason.RingThick, (line[0].Radius, distance))
           let arcs = (line.Choose(arc => arc.Clears(distance) ? Some(arc.Moved(distance)) : None) + line[^1].RoundJoin(distance)).Strict()
           let last = arcs[^1]
           from joints in Products.Each(arcs.Zip(arcs.Tail), static (pair, at) => Joint(pair.First, pair.Second, at))
           select Struck(arcs[0].Start, arcs.Zip(joints.Add(Crown(last.Center, last.Radius)), static (arc, end) => new Stroke(arc.Center, end)));

    private bool Clears(double distance) => Radius > double.CopySign(distance, Sweep);

    private ArchArc Moved(double distance) => this with { Start = Center + ((Start - Center) * (1d - (double.CopySign(distance, Sweep) / Radius))) };

    private Seq<ArchArc> RoundJoin(double distance)
        => Sweep < 0d ? [] : Struck(End + ((Center - End) * (distance / Radius)), [new(End, End + new Complex(0d, distance))]);

    private static Fin<Complex> Joint(ArchArc arc, ArchArc next, int at) {
        (double radius, double other, double apart) = (arc.Radius, next.Radius, Complex.Abs(next.Center - arc.Center));
        Complex axis = (next.Center - arc.Center) / apart;
        double along = (apart + (((radius * radius) - (other * other)) / apart)) / 2d;
        double across = double.CopySign(double.Sqrt(double.Max((radius * radius) - (along * along), 0d)), ((arc.End - arc.Center) / axis).Imaginary);
        return Complex.Abs(arc.End - next.Start) <= RhinoMath.ZeroTolerance
            ? arc.End
            : Fault.Unless(double.Abs(along) <= radius + RhinoMath.ZeroTolerance, ArchReason.RingThick, (radius, other), at).Map(_ => arc.Center + (axis * new Complex(along, across)));
    }
}

internal sealed record ArchConstruction(Interval RiseRatios, Func<double, Intrados> Drawn);

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchCrown {
    public static readonly ArchCrown Rounded = new(nameof(Rounded), 0d, double.Pi / 2d);
    public static readonly ArchCrown Pointed = new(nameof(Pointed), 0.5, double.Pi / 3d);

    public double Center { get; }
    public double Sweep { get; }
}

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class Arch {

    // --- [PROPORTIONS]

    private static readonly double s_equilateralRise = double.Sqrt(3d) / 2d;
    private static readonly double s_ogeeRise = (1d + double.Sqrt(2d)) / 2d;
    private static readonly ArchConstruction s_persianConstruction = Fixed(Haunched(new(0.5 - double.Sqrt(0.5), 0d), new(0.5, -double.Sqrt(0.5))));
    private static readonly IterableNE<ArchCrown> s_eitherCrown = IterableNE.create(ArchCrown.Rounded, ArchCrown.Pointed);

    // --- [ARCHES]

    public static readonly Arch Semicircular = new(nameof(Semicircular), "Semicircular", "Semicircular arch: half circle on the span", ArchCrown.Rounded, Fixed([Centered(0d, 0.5)]));
    public static readonly Arch Segmental = new(nameof(Segmental), "Segmental", "Segmental arch: circle segment rising less than half the span", ArchCrown.Rounded,
        Rising(0d, 0.5, static rise => [Centered(0d, rise)]));
    public static readonly Arch Horseshoe = new(nameof(Horseshoe), "Horseshoe", "Horseshoe arch: circle arc reaching wider than the span", ArchCrown.Rounded,
        Rising(0.5, double.PositiveInfinity, static rise => [Centered(0d, rise)]));
    public static readonly Arch PointedHorseshoe = new(nameof(PointedHorseshoe), "Pointed Horseshoe", "Pointed horseshoe arch: two arcs reaching wider than the span and meeting in a point", ArchCrown.Pointed,
        Rising(double.Sqrt(5d / 12d), double.PositiveInfinity, static rise => [Centered(1d / 6d, rise)]));
    public static readonly Arch Equilateral = new(nameof(Equilateral), "Equilateral", "Equilateral arch: two arcs with radius equal to the span", ArchCrown.Pointed, Fixed([Gothic(s_equilateralRise)]));
    public static readonly Arch Lancet = new(nameof(Lancet), "Lancet", "Lancet arch: pointed arch with radius longer than the span", ArchCrown.Pointed,
        Rising(s_equilateralRise, double.PositiveInfinity, static rise => [Gothic(rise)]));
    public static readonly Arch Drop = new(nameof(Drop), "Drop", "Drop arch: pointed arch with radius shorter than the span", ArchCrown.Pointed, Rising(0.5, s_equilateralRise, static rise => [Gothic(rise)]));
    public static readonly Arch ThreeCenteredOgee = new(nameof(ThreeCenteredOgee), "Three-Centered Ogee", "Three-centered ogee arch: semicircle haunches reversing into concave arcs meeting in a point",
        ArchCrown.Pointed, Rising(0.5, s_ogeeRise, static rise => Ogee(rise, 1d / 2d)));
    public static readonly Arch ReverseOgee = new(nameof(ReverseOgee), "Reverse Ogee", "Reverse ogee arch: concave then convex arcs meeting in a rounded crown at a chosen rise below half the span",
        ArchCrown.Rounded, Rising(0d, 0.5, static rise => [
            new(new(-0.5, (rise / 4d) + (1d / (16d * rise))), new(-0.25, rise / 2d)),
            new(new(0d, (3d * rise / 4d) - (1d / (16d * rise))), new(0d, rise))]));
    public static readonly Arch Tented = new(nameof(Tented), "Tented", "Tented arch: four concave arcs rising to a point", ArchCrown.Pointed, Fixed([
        new(new(-0.75, s_equilateralRise / 2d), new(-0.25, s_equilateralRise / 2d)),
        new(new(-0.5, s_equilateralRise), new(0d, s_equilateralRise))]));
    public static readonly Arch FourCenteredOgee = new(nameof(FourCenteredOgee), "Four-Centered Ogee", "Four-centered ogee arch: haunch arcs of a third of the span reversing into concave arcs meeting in a point",
        ArchCrown.Pointed, Rising(0.5, s_ogeeRise, static rise => Ogee(rise, 1d / 3d)));
    public static readonly Arch BasketHandle = new(nameof(BasketHandle), "Basket Handle", "Basket-handle arch: three 60° arcs rising about a third of the span", ArchCrown.Rounded,
        Fixed(Haunched(new(-0.25, 0d), new(0d, -s_equilateralRise / 2d))));
    public static readonly Arch Depressed = new(nameof(Depressed), "Depressed", "Depressed three-centered arch: three arcs at a chosen rise below half the span", ArchCrown.Rounded,
        Rising(0d, 0.5, ThreeCentered));
    public static readonly Arch Tudor = new(nameof(Tudor), "Tudor", "Tudor arch: four arcs, quarter-span haunches turning into a flat pointed crown at a chosen rise up to the Persian rise",
        ArchCrown.Pointed, Rising(0.25, s_persianConstruction.RiseRatios.T1, FourCentered));
    public static readonly Arch Persian = new(nameof(Persian), "Persian", "Persian arch: four arcs, haunches turning 45° into a pointed crown rising just under half the span", ArchCrown.Pointed, s_persianConstruction);
    public static readonly Arch Keel = new(nameof(Keel), "Keel", "Keel arch: flared springing and convex arcs meeting in a point", ArchCrown.Pointed, Fixed([
        new(new(-0.5, 0.25), new(-0.25, 0.25)),
        new(new(0.25, 0.25), ArchArc.Crown(new(0.25, 0.25), 0.5))]));
    public static readonly Arch Cinquefoil = new(nameof(Cinquefoil), "Cinquefoil", "Cinquefoil arch: five lobes", s_eitherCrown, IterableNE.create(5),
        static choice => Foils(choice, choice.Crown == ArchCrown.Pointed ? static guide => ArchArc.Mirror(guide[^2]) : static guide => guide[^1]));
    public static readonly Arch Trefoil = new(nameof(Trefoil), "Trefoil", "Trefoil arch: three lobes", s_eitherCrown, IterableNE.create(3), QuarterFoils);
    public static readonly Arch Multifoil = new(nameof(Multifoil), "Multifoil", "Multifoil arch: odd lobe count centering a lobe at the crown", s_eitherCrown, IterableNE.create(7, 9, 11, 13, 15, 17),
        static choice => Foils(choice, static guide => guide[^1]));
    public static readonly Arch Parabolic = new(nameof(Parabolic), "Parabolic", "Parabolic arch: parabola at a chosen rise", ArchCrown.Rounded, new ArchConstruction(new Interval(0d, double.PositiveInfinity), static rise =>
        new Intrados.Conic(frame => Products.Of(() => NurbsCurve.CreateParabolaFromVertex(frame.At(new(0d, rise)), frame.At(ArchArc.Springing), frame.At(-ArchArc.Springing))))));
    public static readonly Arch Elliptical = new(nameof(Elliptical), "Elliptical", "Elliptical arch: half ellipse at a chosen rise", ArchCrown.Rounded, new ArchConstruction(new Interval(0d, double.PositiveInfinity), static rise =>
        new Intrados.Conic(frame => new Ellipse(frame.At(Complex.Zero), frame.At(ArchArc.Springing), frame.At(new(0d, rise))).ToNurbs(new Interval(0d, double.Pi)))));

    private Arch(string key, string caption, string help, ArchCrown crown, ArchConstruction construction)
        : this(key, caption, help, IterableNE.create(crown), IterableNE.create(1), _ => construction) { }

    public string Caption { get; }
    public string Help { get; }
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

    private static ArchConstruction Foils(ArchChoice choice, Func<Seq<Complex>, Complex> crowned) {
        int divisions = choice.Lobes - 1;
        double step = choice.Crown.Sweep / divisions;
        double radius = 0.5 / (1d - choice.Crown.Center + (2d * double.Sin(step / 2d)));
        Complex center = choice.Crown.Center * radius;
        Seq<Complex> guide = toSeq(Range(0, choice.Lobes)).Map(at => center + Complex.FromPolarCoordinates(radius, double.Pi - (step * at))).Strict();
        Complex crown = crowned(guide);
        Seq<Stroke> lobes = toSeq(Range(0, divisions / 2, 2)).Bind(at => Seq(
            new Stroke(guide[at], center + Complex.FromPolarCoordinates(center.Real + 0.5, double.Pi - (step * at))),
            new Stroke(guide[at], guide[at + 1])));
        return Foiled(lobes.Add(new(crown, ArchArc.Crown(crown, Complex.Abs(guide[^2] - crown)))), double.Sqrt(0.25 + center.Real));
    }

    private static ArchConstruction Foiled(Seq<Stroke> strokes, double enclosure)
        => Fixed(Drawn(strokes) with { Enclosure = ArchArc.Struck(ArchArc.Springing, [Gothic(enclosure)]) });
}

[SmartEnum]
internal sealed partial class ArchFamily {
    public static readonly ArchFamily Circular = new([Arch.Semicircular, Arch.Segmental]);
    public static readonly ArchFamily Horseshoe = new([Arch.Horseshoe, Arch.PointedHorseshoe]);
    public static readonly ArchFamily Gothic = new([Arch.Equilateral, Arch.Lancet, Arch.Drop]);
    public static readonly ArchFamily Ogee = new([Arch.ThreeCenteredOgee, Arch.ReverseOgee, Arch.Tented, Arch.FourCenteredOgee]);
    public static readonly ArchFamily ThreeCentered = new([Arch.BasketHandle, Arch.Depressed]);
    public static readonly ArchFamily FourCentered = new([Arch.Tudor, Arch.Persian, Arch.Keel]);
    public static readonly ArchFamily Multifoil = new([Arch.Cinquefoil, Arch.Trefoil, Arch.Multifoil]);
    public static readonly ArchFamily Conic = new([Arch.Parabolic, Arch.Elliptical]);

    public Seq<Arch> Types { get; }
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchChoice {
    public Arch Type { get; }
    public ArchCrown Crown { get; }
    public int Lobes { get; }

    [IgnoreMember]
    public ArchConstruction Construction => field ??= Type.Construction(this);

    public static ArchVariation<ArchCrown> Crowns { get; } = new(nameof(Crown), static type => toSeq(type.Crowns), static held => held.Crown, static (held, crown) => Validated(held.Type, crown, held.Lobes));

    public static ArchVariation<int> LobeCounts { get; } = new(nameof(Lobes), static type => toSeq(type.Lobes), static held => held.Lobes, static (held, lobes) => Validated(held.Type, held.Crown, lobes));

    public static ArchChoice First(Arch type) => new(type, type.Crowns.Head, type.Lobes.Head);

    public static Fin<ArchChoice> Validated(Arch type, ArchCrown crown, int lobes)
        => TryCreate(type, crown, lobes, out ArchChoice? choice, out Fault<ArchReason>? fault) ? choice : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Arch type, ref ArchCrown crown, ref int lobes)
        => validationError = (Enumerable.Contains(type.Crowns, crown), Enumerable.Contains(type.Lobes, lobes)) switch {
            (false, _) => Fault.Of(ArchReason.CrownOutside, (type, crown)),
            (_, false) => Fault.Of(ArchReason.LobesOutside, (type, lobes)),
            _ => null,
        };
}

internal sealed record ArchVariation<T>(string Caption, Func<Arch, Seq<T>> Offered, Func<ArchChoice, T> Held, Func<ArchChoice, T, Fin<ArchChoice>> Chosen) {
    public Option<Seq<T>> Several(ArchChoice choice) => Some(Offered(choice.Type)).Filter(static offered => offered.Count > 1);
}
