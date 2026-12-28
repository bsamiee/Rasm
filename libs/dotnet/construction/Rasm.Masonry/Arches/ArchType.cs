using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArchCrown {
    [Display(Name = "Round")]
    public static readonly ArchCrown Rounded = new(nameof(Rounded), 0d, double.Pi / 2d);
    public static readonly ArchCrown Pointed = new(nameof(Pointed), 0.5, double.Pi / 3d);

    internal double Center { get; }
    internal double Sweep { get; }
}

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArchFamily {
    public static readonly ArchFamily Circular = new(nameof(Circular)) { Joined = true };
    public static readonly ArchFamily Horseshoe = new(nameof(Horseshoe));
    public static readonly ArchFamily Gothic = new(nameof(Gothic)) { Joined = true };
    public static readonly ArchFamily Ogee = new(nameof(Ogee));
    public static readonly ArchFamily ThreeCentered = new(nameof(ThreeCentered)) { Title = "Three-Centered" };
    public static readonly ArchFamily FourCentered = new(nameof(FourCentered)) { Title = "Four-Centered" };
    public static readonly ArchFamily Persian = new(nameof(Persian));
    public static readonly ArchFamily Kalil = new(nameof(Kalil));
    public static readonly ArchFamily Multifoil = new(nameof(Multifoil));
    public static readonly ArchFamily Catenary = new(nameof(Catenary));
    public static readonly ArchFamily Flat = new(nameof(Flat)) { Joined = true };

    [IgnoreMember]
    private bool Joined { get; init; }

    private static readonly Lazy<FrozenDictionary<ArchFamily, (Seq<ArchType> Types, Option<RiseRange> Range)>> s_catalog =
        new(static () => ArchType.Items.GroupBy(static type => type.Family).ToFrozenDictionary(
            static family => family.Key,
            static family => {
                Seq<ArchType> types = toSeq(family).Strict();
                Seq<RiseRange> ranges = types.Filter(static type => !type.Apart).Choose(static type => type.Rises).Strict();
                Option<RiseRange> range = family.Key.Joined
                    ? Some(new RiseRange(ranges.Map(static held => held.Low).MinBy(static limit => limit.Rise), ranges.Map(static held => held.High).MaxBy(static limit => limit.Rise)) {
                        Proportions = toSeq(ranges.Bind(static held => held.Proportions).OrderBy(static name => name.Rise)).Strict(),
                    })
                    : None;
                return (types, range);
            }));

    [IgnoreMember]
    public string Title { get => field ?? Key; private init; }

    [IgnoreMember]
    public Seq<ArchType> Types => s_catalog.Value[this].Types;

    [IgnoreMember]
    public Option<RiseRange> Range => s_catalog.Value[this].Range;
}

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArchType {
    private static readonly double s_equilateral = double.Sqrt(3d) / 2d;
    private static readonly double s_square = double.Sqrt(double.Pow(double.Sqrt(0.5) + 0.25, 2d) - 0.0625) - 0.5;
    private static readonly double s_steepest = (1d + double.Sqrt(2d)) / 2d;
    private static readonly double s_ovoid = 3d / 4d;
    private static readonly double s_bisected = Circled(45d);
    private static readonly double s_sixth = Circled(60d);
    private static readonly double s_squared = Crowned(haunch: 0.5, depth: 0.5);
    private static readonly RiseLimit s_halfCircle = new(0.5, MasonryReason.HalfCirclePassed);
    private static readonly RiseLimit s_chained = new(0.05, MasonryReason.Sunk);
    private static readonly Seq<ArchCrown> s_eitherCrown = [ArchCrown.Rounded, ArchCrown.Pointed];
    private static readonly ArchName s_fourth = new("Quarter of the span", 0.25);
    private static readonly ArchName s_third = new("Third of the span", 1d / 3d);
    private static readonly ArchName s_half = new("Half the span", 0.5);
    private static readonly ArchName s_whole = new("High as the span", 1d);
    private static readonly RiseRange s_ogee = Range(new RiseLimit(0.5, MasonryReason.HaunchSinks), new RiseLimit(s_steepest, MasonryReason.HaunchStraightens),
        new ArchName("Haunch turns 90°", 0.5),
        new ArchName("Ogee, haunch turns 60°", s_equilateral) { Spellings = ["ogee arch", "contrasted arch", "arc en accolade", "arc à contre-courbures"], Source = ArchSource.Bloxam },
        new ArchName("Haunch turns 45°", s_steepest));

    private static Seq<ArchName> Returns(double offset, params Seq<string> spellings)
        => [new("Returns a third of its radius", Returned(1d / 3d, offset)) { Spellings = spellings }, new("Returns half its radius", Returned(0.5d, offset)), s_whole];

    private static RiseRange Range(RiseLimit low, RiseLimit high, params Seq<ArchName> proportions) => new(low, high) { Proportions = proportions };

    private static readonly Func<double, Complex> s_skewback = static slope => new(0d, -double.Tan(slope) / 2d);

    private static readonly Func<double, Func<ArchProfile>, Option<Complex>> s_crowning = static (_, profile) => profile().Arcs.At(1).Map(static arc => arc.Center);

    private static double Segment(double degrees) => double.Tan(double.DegreesToRadians(degrees) / 4d) / 2d;

    private static double Returned(double share, double offset = 0d) {
        double radius = (0.5 + offset) / double.Sqrt(1d - share * share);
        return share * radius + double.Sqrt((radius - offset) * (radius + offset));
    }

    private static double Pointed(double radius) => double.Sqrt(radius - 0.25);

    private static double Crowned(double haunch, double depth, double plumb = 0.5) {
        double radius = double.Hypot(plumb + 0.5 - haunch, depth) + haunch;
        return double.Sqrt((radius - plumb) * (radius + plumb)) - depth;
    }

    private static double Standing(double apart) => double.Hypot(0.5, apart / 2d);

    private static double Lying(double inward) => double.Sqrt(inward * (1d - inward));

    private static double Circled(double degrees) {
        (double sine, double cosine) = double.SinCos(double.DegreesToRadians(degrees));
        return double.Sqrt(1d - cosine * cosine / 4d) - sine / 2d;
    }

    public ArchFamily Family { get; }
    public string Help { get; }
    [IgnoreMember]
    public string Title { get => field ?? Key; private init; }
    [IgnoreMember]
    public Option<RiseRange> Rises { get; private init; }
    [IgnoreMember]
    private Seq<ArchName> Called { get; init; }
    [IgnoreMember]
    public double Start { get; private init; }
    [IgnoreMember]
    internal bool Apart { get; private init; }
    [IgnoreMember]
    internal Option<Func<double, Complex>> Focus { get; private init; }
    [IgnoreMember]
    public Seq<ArchCrown> Crowns { get; private init; } = [ArchCrown.Rounded];
    [IgnoreMember]
    public Option<int> Lobes { get; private init; }
    [IgnoreMember]
    internal Func<ArchProfile, Seq<Mark>> Marking { get; private init; } = static _ => [];
    [IgnoreMember]
    internal Func<double, Func<ArchProfile>, Option<Complex>> Pin { get; private init; } = static (_, profile) => profile().Arcs.Head.Map(static arc => arc.Center);

    [Description("Names this construction goes by, each at its own rise")]
    public Seq<ArchName> Names
        => Rises.Map(static range => range.Proportions).IfNone(() => Called.Map(name => name with { Rise = Struck(Crowns[0], Lobes.IfNone(1), 0d).Rise }));

    public bool HasSkewback => Focus.IsSome;

    [UseDelegateFromConstructor]
    internal partial ArchProfile Struck(ArchCrown crown, int lobes, double rise);

    // --- [CIRCULAR]

    public static readonly ArchType Semicircular = new(nameof(Semicircular), ArchFamily.Circular, "Half circle on the span",
        static (_, _, _) => ArchProfile.Of(StruckArcs.Centered(0d, 0.5))) {
        Rises = Range(s_halfCircle, s_halfCircle, new ArchName("Half circle", 0.5) {
            Persian = "نیم دایره", Spellings = ["هلالی", "دور تمام", "halali", "round arch", "arc en plein cintre"], Source = ArchSource.Bond,
        }),
        Start = 0.5,
    };
    public static readonly ArchType Segmental = new(nameof(Segmental), ArchFamily.Circular, "Circle segment rising less than half the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Centered(0d, rise))) {
        Rises = Range(new RiseLimit(0.02, MasonryReason.Sunk), s_halfCircle,
            new ArchName("Sixth of a circle", Segment(60d)), new ArchName("Quarter circle", Segment(90d)),
            new ArchName("Segmental, third of a circle", Segment(120d)) { Spellings = ["arc bombé"], Source = ArchSource.Viollet }),
        Start = Segment(120d),
        Marking = static profile => [SettingOut.Opening(profile.Arcs[0])],
    };

    // --- [HORSESHOE]

    public static readonly ArchType Horseshoe = new(nameof(Horseshoe), ArchFamily.Horseshoe, "Circle arc reaching wider than the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Centered(0d, rise))) {
        Rises = Range(new RiseLimit(0.5, MasonryReason.HalfCircleMissed), double.PositiveInfinity, Returns(0d, "arc outrepassé", "arc en fer à cheval")),
        Start = Returned(1d / 3d),
        Marking = static profile => SettingOut.Horseshoe(profile.Arcs[0].Circle),
    };
    public static readonly ArchType PointedHorseshoe = new(nameof(PointedHorseshoe), ArchFamily.Horseshoe, "Two arcs reaching wider than the span and meeting in a point",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Centered(1d / 6d, rise))) {
        Title = "Pointed Horseshoe",
        Rises = Range(new RiseLimit(double.Sqrt(5d / 12d), MasonryReason.NothingReturns), double.PositiveInfinity, Returns(1d / 6d)),
        Start = Returned(1d / 3d, 1d / 6d),
        Marking = static profile => SettingOut.Horseshoe(profile.Arcs[0].Circle, pointed: true),
    };
    public static readonly ArchType LobedHorseshoe = new(nameof(LobedHorseshoe), ArchFamily.Horseshoe, "Horseshoe circle cut into lobes",
        static (_, lobes, rise) => StruckArcs.Foils(ArchCrown.Rounded, lobes, rise - 0.25 / rise)) {
        Title = "Lobed Horseshoe",
        Rises = Range(new RiseLimit(0.5, MasonryReason.LobeUnfooted), double.PositiveInfinity, Returns(0d)),
        Start = Returned(1d / 3d),
        Lobes = 9,
        Marking = static profile => SettingOut.FoilCircle(profile, double.Tau) + SettingOut.Returned(profile.Arcs[0].Circle),
    };

    // --- [GOTHIC]

    public static readonly ArchType Equilateral = new(nameof(Equilateral), ArchFamily.Gothic, "Two arcs with radius equal to the span",
        static (_, _, _) => ArchProfile.Of(StruckArcs.Gothic(s_equilateral))) {
        Rises = Range(s_equilateral, s_equilateral,
            new ArchName("Equilateral", s_equilateral) { Source = ArchSource.Villard },
            new ArchName("Tiers-point, equilateral", s_equilateral) { Spellings = ["arc en tiers-point"], Source = ArchSource.Frezier }),
        Start = s_equilateral,
    };
    public static readonly ArchType Lancet = new(nameof(Lancet), ArchFamily.Gothic, "Pointed arch with radius longer than the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Gothic(rise))) {
        Rises = Range(new RiseLimit(s_equilateral, MasonryReason.ShortOfEquilateral), double.PositiveInfinity,
            new ArchName("Lancet, high as the span", 1d) { Spellings = ["lancette", "acute arch"], Source = ArchSource.Bond }),
        Start = Pointed(5d / 4d),
        Marking = static profile => SettingOut.Offset(profile.Arcs[0], MarkSubject.CenterOutside),
    };
    public static readonly ArchType Drop = new(nameof(Drop), ArchFamily.Gothic, "Pointed arch with radius shorter than the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Gothic(rise))) {
        Rises = Range(new RiseLimit(0.5, MasonryReason.HalfCircleMissed), new RiseLimit(s_equilateral, MasonryReason.PastEquilateral),
            new ArchName("Tiers-point, on thirds", Pointed(2d / 3d)) { Spellings = ["arc en tiers-point", "pointed third"], Source = ArchSource.Viollet },
            new ArchName("Kashani's fourth", Pointed(2d / 3d)) { Persian = "طاق چهارم کاشانی", Spellings = ["الوجه الرابع", "al-Kashi fourth method"], Source = ArchSource.Kashani },
            new ArchName("Quint-point", Pointed(4d / 5d)) { Spellings = ["quinte-point", "pointed fifth"], Source = ArchSource.Villard }),
        Start = Pointed(4d / 5d),
        Marking = static profile => SettingOut.Offset(profile.Arcs[0], MarkSubject.CenterInside),
    };
    public static readonly ArchType SegmentalPointed = new(nameof(SegmentalPointed), ArchFamily.Gothic, "Two flat arcs with their centers plumb below the feet",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Centered(0.5, rise))) {
        Title = "Segmental Pointed", Apart = true,
        Rises = Range(new RiseLimit(0.02, MasonryReason.Sunk), new RiseLimit(s_equilateral, MasonryReason.CentersLevel),
            new ArchName("Kashani's fifth", double.Sqrt(7d) / 2d - 1d) {
                Persian = "طاق پنجم کاشانی", Spellings = ["الوجه الخامس", "al-Kashi fifth method", "pointed segmental arch"], Source = ArchSource.Kashani,
            }),
        Start = double.Sqrt(7d) / 2d - 1d, Marking = SettingOut.Spanned,
    };
    public static readonly ArchType Triangular = new(nameof(Triangular), ArchFamily.Gothic, "Two straight sides leaning on each other",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Triangular(rise))) {
        Apart = true,
        Rises = Range(s_chained, double.PositiveInfinity,
            new ArchName("Triangular, square at the crown", 0.5) { Persian = "پوشش مثلثی", Spellings = ["چپری", "chapari", "triangular-headed arch", "straight-lined pointed arch"], Source = ArchSource.Bloxam },
            new ArchName("Equilateral triangle", s_equilateral)),
        Start = 0.5,
    };

    // --- [OGEE]

    public static readonly ArchType ThreeCenteredOgee = Ogee(nameof(ThreeCenteredOgee), "Three-Centered Ogee", 1d / 2d,
        "Half-span haunches turning into hollow arcs that meet in a point");
    public static readonly ArchType FourCenteredOgee = Ogee(nameof(FourCenteredOgee), "Four-Centered Ogee", 1d / 3d,
        "Haunches of a third of the span turning into hollow arcs that meet in a point");

    private static ArchType Ogee(string key, string title, double haunch, string description)
        => new(key, ArchFamily.Ogee, description, (_, _, rise) => ArchProfile.Of(StruckArcs.Ogee(rise, haunch))) {
            Title = title, Rises = s_ogee, Start = s_equilateral, Marking = SettingOut.TurnedOver, Pin = s_crowning,
        };

    public static readonly ArchType ReverseOgee = new(nameof(ReverseOgee), ArchFamily.Ogee, "Hollow haunches turning into a rounded crown",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.ReverseOgee(rise))) {
        Title = "Reverse Ogee",
        Rises = Range(new RiseLimit(0.04, MasonryReason.Sunk), new RiseLimit(0.5, MasonryReason.HaunchFolds), s_fourth, s_third, new ArchName("Two quarter circles", 0.5)),
        Start = 1d / 3d,
        Pin = static (rise, _) => Some(new Complex(ArchProfile.Foot.Real / 2d, rise / 2d)),
        Marking = static profile => [
            new Mark.Trace(ArchProfile.Foot, new(0d, profile.Rise)) { Line = MarkLine.Guide },
            new Mark.Point(new(ArchProfile.Foot.Real / 2d, profile.Rise / 2d)) { Subject = MarkSubject.ReturnMidway },
        ],
    };
    public static readonly ArchType Inflexed = new(nameof(Inflexed), ArchFamily.Ogee, "Two hollow arcs rising to a point, their centers above the arch",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Hollow(rise))) {
        Rises = Range(s_chained, double.PositiveInfinity,
            new ArchName("Inflexed, third of the span", 1d / 3d) {
                Spellings = ["arc infléchi", "inflected arch", "einfacher Vorhangbogen", "konkaver Spitzbogen"], Source = ArchSource.Barbier,
            },
            new ArchName("Hollow quarter circles", 0.5), s_whole),
        Start = 1d / 3d,
        Marking = static profile => [
            new Mark.Trace(ArchProfile.Foot, -ArchProfile.Foot) { Line = MarkLine.Guide, Whole = true },
            .. profile.Arcs.Filter(static arc => arc.Radius <= CompassStroke.Reach).Map(static arc => new Mark.Trace(arc.Start, arc.Center, arc.End) { Line = MarkLine.Extension }),
        ],
    };
    public static readonly ArchType Tented = new(nameof(Tented), ArchFamily.Ogee, "Four hollow arcs rising to a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.75, s_equilateral / 2d), new(-0.25, s_equilateral / 2d)), new ArcTurn.To(new(-0.5, s_equilateral), new(0d, s_equilateral))])) {
        Called = [new("Tented") { Spellings = ["draped arch", "Vorhangbogen", "curtain arch"] }],
        Marking = static profile => [
            new Mark.Trace(ArchProfile.Foot, new(0d, profile.Rise)) { Line = MarkLine.Guide },
            new Mark.Trace(new(-0.5, profile.Rise), new(0.5, profile.Rise)) { Line = MarkLine.Extension, Whole = true },
            new Mark.Trace(new(-0.5, profile.Rise), new(-0.75, profile.Rise / 2d)) { Line = MarkLine.Extension },
            new Mark.Point(new(-0.25, profile.Rise / 2d)) { Subject = MarkSubject.MiddleOfSide },
        ],
    };

    // --- [THREE_CENTERED]

    public static readonly ArchType BasketHandle = new(nameof(BasketHandle), ArchFamily.ThreeCentered, "Three 60° arcs rising about a third of the span",
        static (_, _, _) => ArchProfile.Of(StruckArcs.Haunched(ArchProfile.Foot / 2d, new(0d, -s_equilateral / 2d)))) {
        Title = "Basket Handle",
        Called = [new("Basket handle") { Persian = "دسته زنبیلی", Spellings = ["پانیز", "paniz", "dasteh zanbili", "arc en anse de panier", "three-centered arch"], Source = ArchSource.Bond }],
        Marking = static profile => [
            new Mark.Trace(-0.25, 0.25) { Line = MarkLine.Guide, Whole = true },
            SettingOut.Opening(profile.Arcs[1]),
            new Mark.Angle(-0.25, double.Pi * 2d / 3d, double.Pi),
        ],
    };
    public static readonly ArchType Depressed = new(nameof(Depressed), ArchFamily.ThreeCentered, "Three arcs at a chosen rise below half the span",
        static (_, _, rise) => ArchProfile.Of(
        rise.AlmostEqualRelative(0.5, ArchProfile.Tolerance) ? StruckArcs.Centered(0d, 0.5) : StruckArcs.ThreeCentered(rise))) {
        Rises = Range(new RiseLimit(0.04, MasonryReason.Sunk), new RiseLimit(0.5, MasonryReason.HalfEllipse), s_fourth, s_third),
        Start = 1d / 3d, Marking = SettingOut.LaidOff,
    };
    public static readonly ArchType PseudoElliptical = new(nameof(PseudoElliptical), ArchFamily.ThreeCentered, "Five arcs that follow an ellipse, so every joint has a center",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.FiveCentered(rise))) {
        Title = "Pseudo-Elliptical",
        Rises = Range(new RiseLimit(0.14, MasonryReason.CentersMiss), new RiseLimit(0.5, MasonryReason.HalfEllipse), s_fourth, s_third),
        Start = 1d / 3d,
        Marking = static profile => [
            new Mark.Trace(toSeq(Generate.LinearSpacedMap(61, 0d, 1d,
                t => new Complex(double.CosPi(t) / 2d, profile.Rise * double.SinPi(t))))) { Line = MarkLine.Extension, Whole = true },
        ],
    };
    public static readonly ArchType Sasanian = new(nameof(Sasanian), ArchFamily.ThreeCentered, "Haunches struck from the opposite foot and rounded over, higher than half the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Raised(rise, haunch: 1d))) {
        Rises = Range(new RiseLimit(0.5, MasonryReason.HalfCircleMissed), new RiseLimit(5d / 6d, MasonryReason.CrownTightens),
            new ArchName("Sasanian, on a 3-4-5 triangle", s_ovoid) { Source = ArchSource.Izadpanah }),
        Start = s_ovoid, Pin = s_crowning, Marking = SettingOut.RightTriangle,
    };

    // --- [FOUR_CENTERED]

    public static readonly ArchType Tudor = new(nameof(Tudor), ArchFamily.FourCentered, "Quarter-span haunches turning into a flat pointed crown",
        static (_, _, rise) => StruckArcs.FourCentered(rise, haunch: 0.25, plumb: 0.25)) {
        Rises = Range(new RiseLimit(0.25, MasonryReason.CrownLevel), new RiseLimit(double.Sqrt(0.5), MasonryReason.CentersLevel),
            new ArchName("Tudor, centers on a square", s_square) { Spellings = ["four-centered arch", "four-centred arch"], Source = ArchSource.Bond }),
        Start = s_square,
        Pin = s_crowning,
        Marking = static profile => [
            new Mark.Trace(ArchProfile.Foot, -ArchProfile.Foot) { Line = MarkLine.Guide, Whole = true },
            .. profile.Arcs.At(1).Map(static arc => arc.Center).Filter(static center => center.Imaginary > -1.7).Map(static center => Seq<Mark>(
                new Mark.Trace(center.Real, center) { Line = MarkLine.Guide },
                new Mark.Trace(-Complex.Conjugate(center), center) { Line = MarkLine.Guide, Whole = true })).IfNone([]),
        ],
    };
    public static readonly ArchType Keel = new(nameof(Keel), ArchFamily.FourCentered, "Flared springing and round arcs meeting in a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.5, 0.25), new(-0.25, 0.25)), new ArcTurn.To(new(0.25, 0.25), StruckArcs.Apex(new(0.25, 0.25), 0.5))])) {
        Marking = static _ => [
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Line = MarkLine.Guide, Whole = true, Subject = MarkSubject.EquilateralTriangle },
            new Mark.Trace(ArchProfile.Foot, new(-0.5, 0.25)) { Line = MarkLine.Extension },
        ],
    };

    // --- [PERSIAN]

    public static readonly ArchType PanjOHaft = Plumbed(nameof(PanjOHaft), "Panj-o-haft", 1d - double.Sqrt(0.5), "Small haunches turning into long arcs struck from plumb below the opposite foot", [
        new("Panj-o-haft, steep", Crowned(1d - double.Sqrt(0.5), double.Sqrt(0.5))) {
            Persian = "پنج او هفت تند", Spellings = ["پنج و هفت تند", "پنج ا هفت تند", "جناغی", "panj-o-haft-e tond", "panj o haft tond", "jenaghi", "five and seven", "Persian arch"], Source = ArchSource.Memarian,
        },
        new("Panj-o-haft, blunt", Crowned(1d - double.Sqrt(0.5), 1d)) {
            Persian = "پنج او هفت کند", Spellings = ["پنج و هفت کند", "پنج ا هفت کند", "panj-o-haft-e kond", "panj o haft kond"], Source = ArchSource.Memarian,
        },
    ], marking: SettingOut.HalfDiagonal);
    public static readonly ArchType PanjOHaftOnTenths = Plumbed(nameof(PanjOHaftOnTenths), "Panj-o-haft on Tenths", 0.3,
        "Haunches of three tenths of the span turning into arcs struck from plumb below the opposite foot", [
        new("Panj-o-haft, steep, on tenths", Crowned(0.3, 0.7)) {
            Persian = "پنج و هفت تند", Spellings = ["پنج او هفت تند", "panj-o-haft-e tond", "panj o haft tond"], Source = ArchSource.Kheshtazin,
        },
    ]);
    public static readonly ArchType Kofteh = new(nameof(Kofteh), ArchFamily.Persian, "Six arcs, the lower four a panj-o-haft over half the span", static (_, _, _) => ArchProfile.Of(StruckArcs.SixCentered())) {
        Title = "Panj-o-haft, Flat",
        Called = [new("Panj-o-haft, flat") {
            Persian = "پنج او هفت کفته",
            Spellings = ["پنج ا هفت کفته", "پنج او هفت کند خوابیده", "پنج پرگاره", "شش پرگاری", "panj-o-haft-e kofteh", "kafteh", "kond-e khabideh", "panj pargareh"], Source = ArchSource.PlanPajuhesh,
        }],
        Marking = SettingOut.Quartered,
    };
    public static readonly ArchType ShakhBozi = Plumbed(nameof(ShakhBozi), "Shakh-bozi", 1d / 3d, "Haunches of a third of the span turning into arcs struck from plumb below the opposite foot", [
        new("Shakh-bozi, steep", Crowned(1d / 3d, 2d * s_equilateral * 2d / 3d)) { Persian = "شاخ بزی تند", Spellings = ["shakh-e bozi", "goat horn arch"], Source = ArchSource.PlanPajuhesh },
        new("Se-bakhshi, steep", Crowned(1d / 3d, 0.5)) { Persian = "سه بخشی تند", Spellings = ["se-bakhshi-ye tond", "three-part arch"], Source = ArchSource.PlanPajuhesh },
    ]);
    public static readonly ArchType SeBakhshi = Plumbed(nameof(SeBakhshi), "Se-bakhshi", 0.25, "Haunches of a quarter of the span turning into arcs struck from plumb below the opposite foot", [
        new("Se-bakhshi, blunt", Crowned(0.25, 1d)) { Persian = "سه بخشی کند", Spellings = ["se-bakhshi-ye kond", "three-part arch"], Source = ArchSource.PlanPajuhesh },
        new("Shakh-bozi, blunt, on quarters", Crowned(0.25, 2d * s_equilateral * 0.75)) { Persian = "شاخ بزی کند", Spellings = ["shakh-e bozi-ye kond"], Source = ArchSource.PlanPajuhesh },
    ]);
    public static readonly ArchType HashtOPanj = Plumbed(nameof(HashtOPanj), "Hasht-o-panj", 0.2, "Haunches of a fifth of the span turning into arcs struck from plumb below the opposite foot", [
        new("Hasht-o-panj", Crowned(0.2, 16d / 15d)) { Persian = "هشت او پنج", Spellings = ["هشت و پنج", "eight and five"], Source = ArchSource.Artair },
    ]);
    public static readonly ArchType ShakhBoziOnSixths = Plumbed(nameof(ShakhBoziOnSixths), "Shakh-bozi on Sixths", 1d / 6d,
        "Haunches of a sixth of the span turning into arcs struck from plumb below the opposite foot", [
        new("Shakh-bozi, blunt, on sixths", Crowned(1d / 6d, 2d * s_equilateral * 5d / 6d)) { Persian = "شاخ بزی کند", Spellings = ["shakh-e bozi-ye kond"], Source = ArchSource.Artair },
    ]);
    public static readonly ArchType PaToPa = Plumbed(nameof(PaToPa), "Pa-to-pa", 0.5, "Half circle turning into arcs struck from plumb below the opposite foot", [
        new("Pa-to-pa", s_squared) { Persian = "پا تو پا", Spellings = ["پاتوپا", "پا تو پای ساده", "patopa", "foot to foot"], Source = ArchSource.Artair },
        new("Kashani's second", s_squared) { Persian = "طاق دوم کاشانی", Spellings = ["الوجه الثانی", "al-Kashi second method"], Source = ArchSource.Kashani },
        new("Pa-to-pa, blunt", Crowned(0.5, s_equilateral)) { Persian = "پا تو پای کند", Spellings = ["پاتوپای کند", "patopa-ye kond"], Source = ArchSource.Artair },
        new("Pa-to-pa, steep", Crowned(0.5, s_equilateral / 3d)) { Persian = "پا تو پای تند", Spellings = ["پاتوپای تند", "patopa-ye tond"], Source = ArchSource.Artair },
        new("Shabdari, blunt, from below the foot", s_squared) { Persian = "شبدری کند", Spellings = ["shabdari-ye kond"], Source = ArchSource.Kheshtazin },
        new("Shabdari, steep, from below the foot", Crowned(0.5, s_equilateral - 0.5)) { Persian = "شبدری تند", Spellings = ["shabdari-ye tond"], Source = ArchSource.Kheshtazin },
    ]);
    public static readonly ArchType KashaniThird = Plumbed(nameof(KashaniThird), "Kashani's Third", 9d / 16d, "Haunches struck from past the middle, for the widest arches", [
        new("Kashani's third", Crowned(9d / 16d, 0.5, 9d / 16d)) { Persian = "طاق سوم کاشانی", Spellings = ["الوجه الثالث", "al-Kashi third method"], Source = ArchSource.Kashani },
    ], plumb: 9d / 16d);
    public static readonly ArchType Shabdari = new(nameof(Shabdari), ArchFamily.Persian, "Half circle turning into arcs of the full span, struck from the far side of the circle",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.OnCircle(rise))) {
        Rises = Range(new RiseLimit(0.5, MasonryReason.HalfCircleMissed), new RiseLimit(s_equilateral, MasonryReason.PastEquilateral),
            new ArchName("Shabdari, blunt", s_bisected) {
                Persian = "شبدری کند", Spellings = ["شبدری ساده", "شپدری", "شبدره", "shabdari-ye kond", "shabdari-ye sadeh", "shapdari", "clover arch"], Source = ArchSource.PlanPajuhesh,
            },
            new ArchName("Shabdari, blunt, on sixths", s_sixth) { Persian = "شبدری کند", Spellings = ["shabdari-ye kond"], Source = ArchSource.Artair },
            new ArchName("Shabdari, flat", s_sixth) { Persian = "شبدری کفته", Spellings = ["shabdari-ye kofteh", "shabdari-ye kafteh"], Source = ArchSource.Kheshtazin },
            new ArchName("Kashani's first", s_sixth) { Persian = "طاق اول کاشانی", Spellings = ["الوجه الاول", "al-Kashi first method"], Source = ArchSource.Kashani },
            new ArchName("Shabdari, steep", Circled(30d)) { Persian = "شبدری تند", Spellings = ["shabdari-ye tond"], Source = ArchSource.PlanPajuhesh }),
        Start = s_bisected, Pin = s_crowning, Marking = SettingOut.Diameters,
    };
    public static readonly ArchType Chamaneh = new(nameof(Chamaneh), ArchFamily.Persian, "Two ellipses crossing at the crown, each drawn from pegs at a foot and at the middle",
        static (_, _, rise) => new ArchProfile(new ProfileLine.Ellipse(rise, SettingOut.OuterPeg(rise) / 2d))) {
        Rises = Range(new RiseLimit(0.5, MasonryReason.HalfCircleMissed), new RiseLimit(2d / 3d, MasonryReason.PegPassed),
            new ArchName("Chamaneh", 2d / 3d) {
                Persian = "چمانه", Spellings = ["سروک", "سه و چهار", "بیان", "دولنگه", "chamana", "soruk", "seh-o-chahar", "three and four", "bayan", "do-langeh"], Source = ArchSource.ParsiForum,
            }),
        Start = 2d / 3d, Pin = static (rise, _) => Some(new Complex(SettingOut.OuterPeg(rise), 0d)), Marking = SettingOut.Pegs,
    };

    private static ArchType Plumbed(string key, string title, double haunch, string description, Seq<ArchName> names, double plumb = 0.5,
        Func<ArchProfile, Seq<Mark>>? marking = null) {
        double past = double.Max(0d, haunch - 0.5);
        return new(key, ArchFamily.Persian, description, (_, _, rise) => StruckArcs.FourCentered(rise, haunch, plumb)) {
            Title = title, Start = names[0].Rise, Pin = s_crowning, Marking = marking ?? SettingOut.Plumbed,
            Rises = Range(new RiseLimit(double.Sqrt((haunch - past) * (haunch + past)), MasonryReason.CrownLevel),
                new RiseLimit(double.Sqrt(0.25 + plumb), MasonryReason.CentersLevel), names),
        };
    }

    // --- [KALIL]

    public static readonly ArchType Kalil = new(nameof(Kalil), ArchFamily.Kalil, "Coved haunches with a flat rounded crown seated a step above them", static (_, _, rise) => StruckArcs.Kalil(rise)) {
        Rises = Range(new RiseLimit(0.26, MasonryReason.CrownLevel), new RiseLimit(double.Sqrt(0.125), MasonryReason.CentersLevel),
            new ArchName("Kalil", double.Sqrt(0.125)) { Persian = "کلیل دستوری", Spellings = ["کلیل", "kolil", "kelil", "kalil-e dasturi", "Persian arch"], Source = ArchSource.PlanPajuhesh },
            new ArchName("Kalil, steep, on six centers", double.Hypot(0.25, 0.25 + double.Sqrt(0.125)) - double.Sqrt(0.125)) {
                Persian = "کلیل تند پنج او هفت", Spellings = ["kalil-e tond"], Source = ArchSource.Artair,
            },
            new ArchName("Kalil, blunt, on six centers", double.Sqrt(0.625) - 0.5) { Persian = "کلیل کند پنج او هفت", Spellings = ["kalil-e kond"], Source = ArchSource.Artair }),
        Start = double.Sqrt(0.625) - 0.5, Marking = SettingOut.Quartered,
    };
    public static readonly ArchType KalilAzari = new(nameof(KalilAzari), ArchFamily.Kalil, "Sixth of a circle on each side, and a crown a step above them on the same center",
        static (_, _, _) => StruckArcs.KalilAzari()) {
        Title = "Kalil, Azari",
        Called = [new("Kalil, Azari") { Persian = "کلیل آذری", Spellings = ["kalil-e azari", "kolil-e azari", "kelil-e azari"], Source = ArchSource.PlanPajuhesh }],
    };
    public static readonly ArchType KalilKamashi = new(nameof(KalilKamashi), ArchFamily.Kalil, "Se-bakhshi haunches with a pointed crown a step outside them",
        static (_, _, _) => StruckArcs.KalilKamashi()) {
        Title = "Kalil, Kamashi",
        Called = [new("Kalil, Kamashi") { Persian = "کلیل کمشی", Spellings = ["kalil-e kamashi", "kolil-e kamashi", "kelil-e kamashi"], Source = ArchSource.PlanPajuhesh }],
    };

    // --- [MULTIFOIL]

    public static readonly ArchType Trefoil = new(nameof(Trefoil), ArchFamily.Multifoil, "Three lobes", static (crown, _, _) => StruckArcs.QuarterFoils(crown)) {
        Called = [new("Trefoil") { Spellings = ["round-headed trefoil", "pointed trefoil", "trilobed arch", "arc trilobé"], Source = ArchSource.Bloxam }],
        Crowns = s_eitherCrown,
        Marking = static _ => [
            new Mark.Trace(ArchProfile.Foot, -ArchProfile.Foot) { Line = MarkLine.Guide, Whole = true },
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Line = MarkLine.Guide, Whole = true },
        ],
    };
    public static readonly ArchType Shouldered = new(nameof(Shouldered), ArchFamily.Multifoil, "Level lintel on two hollow corbels", static (_, _, rise) => StruckArcs.Shouldered(rise)) {
        Rises = Range(new RiseLimit(0.25, MasonryReason.LintelSunk), new RiseLimit(s_equilateral / 2d, MasonryReason.LintelRaised),
            new ArchName("Shouldered, third of the span", 1d / 3d) { Spellings = ["square-headed trefoil", "Carnarvon arch", "Caernarfon arch"], Source = ArchSource.Parker }),
        Start = 1d / 3d,
        Marking = static _ => [new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Line = MarkLine.Guide, Whole = true }],
    };
    public static readonly ArchType Quatrefoil = Foiled(nameof(Quatrefoil), "Four lobes with a cusp at the crown", 4);
    public static readonly ArchType Cinquefoil = Foiled(nameof(Cinquefoil), "Five lobes", 5);
    public static readonly ArchType Multifoil = Foiled(nameof(Multifoil), "Variable count of lobes with a cusp at the crown when even", 7, variable: true);

    private static ArchType Foiled(string key, string description, int lobes, bool variable = false)
        => new(key, ArchFamily.Multifoil, description, (crown, count, _) => StruckArcs.Foils(crown, variable ? count : lobes)) {
            Crowns = s_eitherCrown, Lobes = Some(lobes).Filter(_ => variable), Marking = static profile => SettingOut.FoilCircle(profile),
        };

    // --- [CATENARY]

    public static readonly ArchType Catenary = new(nameof(Catenary), ArchFamily.Catenary, "Curve of a hanging chain, turned over", static (_, _, rise) => new ArchProfile(new ProfileLine.Catenary(rise))) {
        Rises = Range(s_chained, double.PositiveInfinity, new ArchName("Least force at the foot", ProfileLine.Catenary.LightestRise), s_half, s_whole),
        Start = 0.5, Marking = SettingOut.Chain, Pin = static (rise, _) => Some(new Complex(0d, -rise)),
    };
    public static readonly ArchType Parabolic = new(nameof(Parabolic), ArchFamily.Catenary, "Parabola at a chosen rise", static (_, _, rise) => new ArchProfile(new ProfileLine.Parabola(rise))) {
        Rises = Range(s_chained, double.PositiveInfinity, new ArchName("Focus on the springing line", 0.25), s_half, s_whole),
        Start = 0.5, Marking = SettingOut.Strings, Pin = static (rise, _) => Some(SettingOut.Focus(rise)),
    };
    public static readonly ArchType Elliptical = new(nameof(Elliptical), ArchFamily.Catenary, "Half ellipse at a chosen rise", static (_, _, rise) => new ArchProfile(new ProfileLine.Ellipse(rise))) {
        Rises = Range(s_chained, double.PositiveInfinity, s_fourth, s_third,
            Kafteh("Kafteh, pegs an eighth of the span in", 1d / 8d), Kafteh("Kafteh, pegs a tenth of the span in", 1d / 10d),
            Kafteh("Kafteh, pegs a sixteenth of the span in", 1d / 16d), Kafteh("Kafteh, pegs a thirty-second of the span in", 1d / 32d),
            new ArchName("Half circle", 0.5),
            new ArchName("Haluchin, blunt", Standing(0.5)) { Persian = "هلوچین کند", Spellings = ["بیز کند", "خاگی", "haluchin-e kond", "biz-e kond", "khagi"], Source = ArchSource.Forutan },
            new ArchName("Haluchin, steep", Standing(1d)) { Persian = "هلوچین تند", Spellings = ["بیز تند", "بیز", "haluchin-e tond", "biz-e tond"], Source = ArchSource.Forutan },
            new ArchName("Bastu", Standing(4d / 3d)) { Persian = "بستو", Spellings = ["تیز", "مازه‌دار تیز", "basto", "tiz"], Source = ArchSource.PersianWikipedia }, s_whole),
        Start = 1d / 3d, Marking = SettingOut.Pins, Pin = static (rise, _) => Some(SettingOut.Pin(rise)),
    };

    private static ArchName Kafteh(string title, double inward)
        => new(title, Lying(inward)) { Persian = "کفته", Spellings = ["مازه‌دار کفته", "kofteh"], Source = ArchSource.PersianWikipedia };

    // --- [FLAT]

    public static readonly ArchType Flat = new(nameof(Flat), ArchFamily.Flat, "Level soffit of wedge stones leaning on sloped abutments", static (_, _, _) => new ArchProfile(new ProfileLine.Level())) {
        Focus = s_skewback, Rises = Range(new RiseLimit(0d, MasonryReason.StonesHang), 0d, new ArchName("Flat") { Spellings = ["level", "flat arch", "plate-bande"], Source = ArchSource.Bond }),
    };
    public static readonly ArchType CamberedJack = new(nameof(CamberedJack), ArchFamily.Flat, "Flat arch with a slight rise, so it never looks to sag",
        static (_, _, rise) => new ArchProfile(rise is 0d ? new ProfileLine.Level() : new ProfileLine.Camber(rise))) {
        Title = "Cambered Jack",
        Focus = s_skewback, Rises = Range(new RiseLimit(0d, MasonryReason.StonesHang), new RiseLimit(1d / 12d, MasonryReason.CamberPassed), new ArchName("Usual camber", 1d / 96d)),
        Start = 1d / 96d,
    };

    // --- [RISE]

    public Option<RiseRange> Own => Rises.Filter(static range => range.Varies);

    public Option<RiseRange> Reach => Shared | Own;

    private Option<RiseRange> Shared => Family.Range.Filter(_ => !Apart);

    public ArchType At(double rise)
        => Shared.Map(range => {
            double held = range.Nearest(rise);
            Seq<ArchType> joined = Family.Types.Filter(static type => !type.Apart);
            return (joined.Find(type => type.Rises.Exists(own => !own.Varies && own.Low.Rise == held)) ||
                joined.Find(type => type.Rises.Exists(own => own.Holds(held)))).IfNone(this);
        }).IfNone(this);
}
