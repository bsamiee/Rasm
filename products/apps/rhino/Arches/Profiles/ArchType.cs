using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.UI.Editing.Properties;
using Rhino;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchFamily {
    public static readonly ArchFamily Circular = new(nameof(Circular));
    public static readonly ArchFamily Horseshoe = new(nameof(Horseshoe));
    public static readonly ArchFamily Gothic = new(nameof(Gothic));
    public static readonly ArchFamily Ogee = new(nameof(Ogee));
    [Display(Name = "Three-Centered")]
    public static readonly ArchFamily ThreeCentered = new(nameof(ThreeCentered));
    [Display(Name = "Four-Centered")]
    public static readonly ArchFamily FourCentered = new(nameof(FourCentered));
    public static readonly ArchFamily Multifoil = new(nameof(Multifoil));
    public static readonly ArchFamily Conic = new(nameof(Conic));
}

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchCrown {
    public static readonly ArchCrown Rounded = new(nameof(Rounded), 0d, double.Pi / 2d);
    public static readonly ArchCrown Pointed = new(nameof(Pointed), 0.5, double.Pi / 3d);

    public double Center { get; }
    public double Sweep { get; }
}

internal sealed record ArchProfile(Interval RiseRatios, Func<double, Fin<ArchLine>> Line);

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchType {

    // --- [PROPORTIONS]

    private static readonly double s_equilateralRise = double.Sqrt(3d) / 2d;
    private static readonly double s_ogeeRise = (1d + double.Sqrt(2d)) / 2d;
    private static readonly ArchProfile s_persian = Fixed(Strokes.Haunched(new(0.5 - double.Sqrt(0.5), 0d), new(0.5, -double.Sqrt(0.5))));
    private static readonly IterableNE<ArchCrown> s_eitherCrown = IterableNE.create(ArchCrown.Rounded, ArchCrown.Pointed);

    // --- [TYPES]

    public static readonly ArchType Semicircular = new(nameof(Semicircular), ArchFamily.Circular, "Semicircular arch: half circle on the span", ArchCrown.Rounded,
        Fixed(Strokes.Centered(0d, 0.5)));
    public static readonly ArchType Segmental = new(nameof(Segmental), ArchFamily.Circular, "Segmental arch: circle segment rising less than half the span", ArchCrown.Rounded,
        Rising(0d, 0.5, static rise => Strokes.Centered(0d, rise)));
    public static readonly ArchType Horseshoe = new(nameof(Horseshoe), ArchFamily.Horseshoe, "Horseshoe arch: circle arc reaching wider than the span", ArchCrown.Rounded,
        Rising(0.5, double.PositiveInfinity, static rise => Strokes.Centered(0d, rise)));
    public static readonly ArchType PointedHorseshoe = new(nameof(PointedHorseshoe), ArchFamily.Horseshoe,
        "Pointed horseshoe arch: two arcs reaching wider than the span and meeting in a point", ArchCrown.Pointed,
        Rising(double.Sqrt(5d / 12d), double.PositiveInfinity, static rise => Strokes.Centered(1d / 6d, rise)));
    public static readonly ArchType Equilateral = new(nameof(Equilateral), ArchFamily.Gothic, "Equilateral arch: two arcs with radius equal to the span", ArchCrown.Pointed,
        Fixed(Strokes.Gothic(s_equilateralRise)));
    public static readonly ArchType Lancet = new(nameof(Lancet), ArchFamily.Gothic, "Lancet arch: pointed arch with radius longer than the span", ArchCrown.Pointed,
        Rising(s_equilateralRise, double.PositiveInfinity, Strokes.Gothic));
    public static readonly ArchType Drop = new(nameof(Drop), ArchFamily.Gothic, "Drop arch: pointed arch with radius shorter than the span", ArchCrown.Pointed,
        Rising(0.5, s_equilateralRise, Strokes.Gothic));
    [Display(Name = "Three-Centered Ogee")]
    public static readonly ArchType ThreeCenteredOgee = new(nameof(ThreeCenteredOgee), ArchFamily.Ogee,
        "Three-centered ogee arch: semicircle haunches reversing into concave arcs meeting in a point", ArchCrown.Pointed,
        Rising(0.5, s_ogeeRise, static rise => Strokes.Ogee(rise, 1d / 2d)));
    public static readonly ArchType ReverseOgee = new(nameof(ReverseOgee), ArchFamily.Ogee,
        "Reverse ogee arch: concave then convex arcs meeting in a rounded crown at a chosen rise below half the span", ArchCrown.Rounded,
        Rising(0d, 0.5, static rise => [
            new ArcTurn.To(new(-0.5, rise / 4d + 1d / (16d * rise)), new(-0.25, rise / 2d)),
            new ArcTurn.To(new(0d, 3d * rise / 4d - 1d / (16d * rise)), new(0d, rise))]));
    public static readonly ArchType Tented = new(nameof(Tented), ArchFamily.Ogee, "Tented arch: four concave arcs rising to a point", ArchCrown.Pointed, Fixed([
        new ArcTurn.To(new(-0.75, s_equilateralRise / 2d), new(-0.25, s_equilateralRise / 2d)),
        new ArcTurn.To(new(-0.5, s_equilateralRise), new(0d, s_equilateralRise))]));
    [Display(Name = "Four-Centered Ogee")]
    public static readonly ArchType FourCenteredOgee = new(nameof(FourCenteredOgee), ArchFamily.Ogee,
        "Four-centered ogee arch: haunch arcs of a third of the span reversing into concave arcs meeting in a point", ArchCrown.Pointed,
        Rising(0.5, s_ogeeRise, static rise => Strokes.Ogee(rise, 1d / 3d)));
    public static readonly ArchType BasketHandle = new(nameof(BasketHandle), ArchFamily.ThreeCentered, "Basket-handle arch: three 60° arcs rising about a third of the span",
        ArchCrown.Rounded,
        Fixed(Strokes.Haunched(new(-0.25, 0d), new(0d, -s_equilateralRise / 2d))));
    public static readonly ArchType Depressed = new(nameof(Depressed), ArchFamily.ThreeCentered, "Depressed three-centered arch: three arcs at a chosen rise below half the span",
        ArchCrown.Rounded, Rising(0d, 0.5, Strokes.ThreeCentered));
    public static readonly ArchType Tudor = new(nameof(Tudor), ArchFamily.FourCentered,
        "Tudor arch: four arcs, quarter-span haunches turning into a flat pointed crown at a chosen rise up to the Persian rise", ArchCrown.Pointed,
        Rising(0.25, s_persian.RiseRatios.T1, Strokes.FourCentered));
    public static readonly ArchType Persian = new(nameof(Persian), ArchFamily.FourCentered,
        "Persian arch: four arcs, haunches turning 45° into a pointed crown rising just under half the span",
        ArchCrown.Pointed, s_persian);
    public static readonly ArchType Keel = new(nameof(Keel), ArchFamily.FourCentered, "Keel arch: flared springing and convex arcs meeting in a point", ArchCrown.Pointed, Fixed([
        new ArcTurn.To(new(-0.5, 0.25), new(-0.25, 0.25)),
        new ArcTurn.To(new(0.25, 0.25), Strokes.Apex(new(0.25, 0.25), 0.5))]));
    public static readonly ArchType Cinquefoil = new(nameof(Cinquefoil), ArchFamily.Multifoil, s_eitherCrown, IterableNE.create(5), "Cinquefoil arch: five lobes",
        static shape => Foiled(Strokes.Foils(shape.Crown, shape.Lobes, shape.Crown.Map<Func<Seq<Complex>, Complex>>(
            rounded: static guide => guide[^1],
            pointed: static guide => -Complex.Conjugate(guide[^2])))));
    public static readonly ArchType Trefoil = new(nameof(Trefoil), ArchFamily.Multifoil, s_eitherCrown, IterableNE.create(3), "Trefoil arch: three lobes",
        static shape => Foiled(Strokes.QuarterFoils(shape.Crown)));
    public static readonly ArchType Multifoil = new(nameof(Multifoil), ArchFamily.Multifoil, s_eitherCrown, IterableNE.create(7, 9, 11, 13, 15, 17),
        "Multifoil arch: odd lobe count centering a lobe at the crown", static shape => Foiled(Strokes.Foils(shape.Crown, shape.Lobes, static guide => guide[^1])));
    public static readonly ArchType Parabolic = new(nameof(Parabolic), ArchFamily.Conic, "Parabolic arch: parabola at a chosen rise", ArchCrown.Rounded,
        new ArchProfile(new Interval(0d, double.PositiveInfinity), static rise => new ArchLine.Conic((conditions, frame, span) =>
            new CurveFit.Parabola(ParabolaPoint.Vertex).Run(conditions, [
                frame.PointAt(Strokes.Springing.Real * span, 0d),
                frame.PointAt(0d, rise * span),
                frame.PointAt(-Strokes.Springing.Real * span, 0d)]))));
    public static readonly ArchType Elliptical = new(nameof(Elliptical), ArchFamily.Conic, "Elliptical arch: half ellipse at a chosen rise", ArchCrown.Rounded,
        new ArchProfile(new Interval(0d, double.PositiveInfinity), static rise => new ArchLine.Conic((conditions, frame, span) =>
            new CurveForm.Elliptic(span / 2d, rise * span) { Angles = new Interval(0d, double.Pi) }.Run(conditions, new Plane(frame.Origin, -frame.XAxis, frame.YAxis)))));

    private ArchType(string key, ArchFamily family, string help, ArchCrown crown, ArchProfile profile)
        : this(key, family, IterableNE.create(crown), IterableNE.create(1), help, _ => profile) { }

    public ArchFamily Family { get; }
    public IterableNE<ArchCrown> Crowns { get; }
    public IterableNE<int> Lobes { get; }
    public string Help { get; }

    [UseDelegateFromConstructor]
    public partial ArchProfile Profile(ArchShape shape);

    // --- [PROFILES]

    private static ArchProfile Fixed(Seq<ArcTurn> line, Option<Seq<ArcTurn>> enclosure = default)
        => (Chained(line), Chained(enclosure.IfNone(line)))
            .Apply(static (inner, outer) => new ArchLine.Struck(inner, outer))
            .As()
            .Map(static struck => new ArchProfile(new Interval(struck.Line.End.Imaginary, struck.Line.End.Imaginary), _ => struck))
            .ThrowIfFail();

    private static ArchProfile Foiled((Seq<ArcTurn> Line, Seq<ArcTurn> Enclosure) foils) => Fixed(foils.Line, foils.Enclosure);

    private static ArchProfile Rising(double least, double most, Func<double, Seq<ArcTurn>> turns)
        => new(new Interval(least, most), rise => Chained(turns(rise))
            .Map(static ArchLine (chain) => new ArchLine.Struck(chain, chain))
            .MapFail(inner => Fault.Of(ArchReason.RiseOutside, rise, inner: inner)));

    private static Fin<ArcChain> Chained(Seq<ArcTurn> turns) => ArcChain.About(Strokes.Springing, turns, RhinoMath.ZeroTolerance);
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchShape : IDomains<ArchShape> {
    public static Seq<DomainRule<ArchShape>> Domains { get; } = [
        DomainRule.Of(static (ArchShape shape) => shape.Crown, static shape => toSeq(shape.Type.Crowns)),
        DomainRule.Of(static (ArchShape shape) => shape.Lobes, static shape => toSeq(shape.Type.Lobes)),
    ];

    public ArchType Type { get; }
    public ArchCrown Crown { get; }
    public int Lobes { get; }

    [IgnoreMember]
    public ArchProfile Profile => field ??= Type.Profile(this);

    public ArchShape Following(ArchType type)
        => new(type, toSeq(type.Crowns).Find(crown => crown == Crown).IfNone(type.Crowns.Head), toSeq(type.Lobes).Find(lobes => lobes == Lobes).IfNone(type.Lobes.Head));

    public static ArchShape First(ArchType type) => new(type, type.Crowns.Head, type.Lobes.Head);

    public static Fin<ArchShape> Validated(ArchType type, ArchCrown crown, int lobes)
        => TryCreate(type, crown, lobes, out ArchShape? shape, out Fault<ArchReason>? fault) ? shape : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref ArchType type, ref ArchCrown crown, ref int lobes)
        => validationError = (Enumerable.Contains(type.Crowns, crown), Enumerable.Contains(type.Lobes, lobes)) switch {
            (false, _) => Fault.Of(ArchReason.CrownOutside, (type, crown)),
            (_, false) => Fault.Of(ArchReason.LobesOutside, (type, lobes)),
            _ => null,
        };
}
