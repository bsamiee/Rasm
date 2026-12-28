using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using MathNet.Numerics;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArchType {
    private static readonly double s_equilateral = double.Sqrt(3d) / 2d;
    private static readonly Complex s_persian = new(0.5, -double.Sqrt(0.5));
    private static readonly ArchProfile s_persianProfile = ArchProfile.Of(StruckArcs.Haunched(s_persian.Real + s_persian.Imaginary, s_persian));
    private static readonly double s_square = double.Sqrt(double.Pow(double.Sqrt(0.5) + 0.25, 2d) - 0.0625) - 0.5;
    private static readonly RiseLimit s_halfCircle = new(0.5, MasonryReason.HalfCirclePassed);
    private static readonly RiseLimit s_chained = new(0.05, MasonryReason.Sunk);
    private static readonly double s_steepest = (1d + double.Sqrt(2d)) / 2d;
    private static readonly Seq<ArchCrown> s_eitherCrown = [ArchCrown.Rounded, ArchCrown.Pointed];
    private static readonly (double Rise, string Name) s_fourth = (0.25, "Quarter of the span");
    private static readonly (double Rise, string Name) s_third = (1d / 3d, "Third of the span");
    private static readonly (double Rise, string Name) s_half = (0.5, "Half the span");
    private static readonly (double Rise, string Name) s_whole = (1d, "High as the span");
    private static Seq<(double Rise, string Name)> Returns(double offset)
        => [(Returned(1d / 3d, offset), "Returns a third of its radius"), (Returned(0.5d, offset), "Returns half its radius"), s_whole];
    private static readonly RiseRange s_ogee = Range(new RiseLimit(0.5, MasonryReason.HaunchSinks), new RiseLimit(s_steepest, MasonryReason.HaunchStraightens),
        (0.5, "Haunch turns 90°"), (s_equilateral, "Haunch turns 60°"), (s_steepest, "Haunch turns 45°"));

    private static RiseRange Range(RiseLimit low, RiseLimit high, params Seq<(double Rise, string Name)> proportions) => new(low, high) { Proportions = proportions };

    private static readonly Func<double, Complex> s_skewback = static slope => new(0d, -double.Tan(slope) / 2d);

    private static readonly Func<double, Func<ArchProfile>, Option<Complex>> s_crowning = static (_, profile) => profile().Arcs.At(1).Map(static arc => arc.Center);

    private static double Segment(double degrees) => double.Tan(double.DegreesToRadians(degrees) / 4d) / 2d;

    private static double Returned(double share, double offset = 0d) {
        double radius = (0.5 + offset) / double.Sqrt(1d - share * share);
        return share * radius + double.Sqrt((radius - offset) * (radius + offset));
    }

    private static double Pointed(double radius) => double.Sqrt(radius - 0.25);

    public ArchFamily Family { get; }
    public string Help { get; }
    [IgnoreMember]
    private Option<string> FormName { get; init; }
    [IgnoreMember]
    public Option<RiseRange> Rises { get; private init; }
    [IgnoreMember]
    public double Start { get; private init; }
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

    public string Title => typeof(ArchType).GetField(Key)?.GetCustomAttribute<DisplayAttribute>()?.GetName() ?? Key;
    [IgnoreMember]
    public string Form => FormName.IfNone(() => CultureInfo.CurrentCulture.TextInfo.ToLower(Title));

    public bool HasSkewback => Focus.IsSome;

    [UseDelegateFromConstructor]
    internal partial ArchProfile Struck(ArchCrown crown, int lobes, double rise);

    // --- [CIRCULAR]

    public static readonly ArchType Semicircular = new(nameof(Semicircular), ArchFamily.Circular, "Half circle on the span",
        static (_, _, _) => ArchProfile.Of(StruckArcs.Centered(0d, 0.5))) {
        Rises = Range(s_halfCircle, s_halfCircle, (0.5, "Half circle")),
        Start = 0.5,
    };
    public static readonly ArchType Segmental = new(nameof(Segmental), ArchFamily.Circular, "Circle segment rising less than half the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Centered(0d, rise))) {
        Rises = Range(new RiseLimit(0.02, MasonryReason.Sunk), s_halfCircle,
            (Segment(60d), "Sixth of a circle"), (Segment(90d), "Quarter circle"), (Segment(120d), "Third of a circle")),
        Start = Segment(120d),
        Marking = static profile => [SettingOut.Opening(profile.Arcs[0])],
    };

    // --- [HORSESHOE]

    public static readonly ArchType Horseshoe = new(nameof(Horseshoe), ArchFamily.Horseshoe, "Circle arc reaching wider than the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Centered(0d, rise))) {
        FormName = "round",
        Rises = Range(new RiseLimit(0.5, MasonryReason.HalfCircleMissed), double.PositiveInfinity, Returns(0d)),
        Start = Returned(1d / 3d),
        Marking = static profile => SettingOut.Horseshoe(profile.Arcs[0].Circle),
    };
    [Display(Name = "Pointed Horseshoe")]
    public static readonly ArchType PointedHorseshoe = new(nameof(PointedHorseshoe), ArchFamily.Horseshoe, "Two arcs reaching wider than the span and meeting in a point",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Centered(1d / 6d, rise))) {
        FormName = "pointed",
        Rises = Range(new RiseLimit(double.Sqrt(5d / 12d), MasonryReason.NothingReturns), double.PositiveInfinity, Returns(1d / 6d)),
        Start = Returned(1d / 3d, 1d / 6d),
        Marking = static profile => SettingOut.Horseshoe(profile.Arcs[0].Circle, pointed: true),
    };
    [Display(Name = "Lobed Horseshoe")]
    public static readonly ArchType LobedHorseshoe = new(nameof(LobedHorseshoe), ArchFamily.Horseshoe, "Horseshoe circle cut into lobes",
        static (_, lobes, rise) => StruckArcs.Foils(ArchCrown.Rounded, lobes, rise - 0.25 / rise)) {
        FormName = "lobed",
        Rises = Range(new RiseLimit(0.5, MasonryReason.LobeUnfooted), double.PositiveInfinity, Returns(0d)),
        Start = Returned(1d / 3d),
        Lobes = 9,
        Marking = static profile => SettingOut.FoilCircle(profile, double.Tau) + SettingOut.Returned(profile.Arcs[0].Circle),
    };

    // --- [GOTHIC]

    public static readonly ArchType Equilateral = new(nameof(Equilateral), ArchFamily.Gothic, "Two arcs with radius equal to the span",
        static (_, _, _) => ArchProfile.Of(StruckArcs.Gothic(s_equilateral))) {
        Rises = Range(s_equilateral, s_equilateral, (s_equilateral, "Equilateral")),
        Start = s_equilateral,
    };
    public static readonly ArchType Lancet = new(nameof(Lancet), ArchFamily.Gothic, "Pointed arch with radius longer than the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Gothic(rise))) {
        Rises = Range(new RiseLimit(s_equilateral, MasonryReason.ShortOfEquilateral), double.PositiveInfinity, s_whole),
        Start = Pointed(5d / 4d),
        Marking = static profile => SettingOut.Offset(profile.Arcs[0], "Outside"),
    };
    public static readonly ArchType Drop = new(nameof(Drop), ArchFamily.Gothic, "Pointed arch with radius shorter than the span",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.Gothic(rise))) {
        Rises = Range(new RiseLimit(0.5, MasonryReason.HalfCircleMissed), new RiseLimit(s_equilateral, MasonryReason.PastEquilateral),
            (Pointed(2d / 3d), "Pointed third"), (Pointed(4d / 5d), "Pointed fifth")),
        Start = Pointed(4d / 5d),
        Marking = static profile => SettingOut.Offset(profile.Arcs[0], "Inside"),
    };

    // --- [OGEE]

    [Display(Name = "Three-Centered Ogee")]
    public static readonly ArchType ThreeCenteredOgee = Ogee(nameof(ThreeCenteredOgee), "three-centered", 1d / 2d,
        "Half-span haunches turning into hollow arcs that meet in a point");
    [Display(Name = "Four-Centered Ogee")]
    public static readonly ArchType FourCenteredOgee = Ogee(nameof(FourCenteredOgee), "four-centered", 1d / 3d,
        "Haunches of a third of the span turning into hollow arcs that meet in a point");

    private static ArchType Ogee(string key, string form, double haunch, string description)
        => new(key, ArchFamily.Ogee, description, (_, _, rise) => ArchProfile.Of(StruckArcs.Ogee(rise, haunch))) {
            FormName = form, Rises = s_ogee, Start = s_equilateral, Marking = SettingOut.TurnedOver, Pin = s_crowning,
        };

    [Display(Name = "Reverse Ogee")]
    public static readonly ArchType ReverseOgee = new(nameof(ReverseOgee), ArchFamily.Ogee, "Hollow haunches turning into a rounded crown",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.ReverseOgee(rise))) {
        FormName = "reverse",
        Rises = Range(new RiseLimit(0.04, MasonryReason.Sunk), new RiseLimit(0.5, MasonryReason.HaunchFolds), s_fourth, s_third, (0.5, "Two quarter circles")),
        Start = 1d / 3d,
        Pin = static (rise, _) => Some(new Complex(ArchProfile.Foot.Real / 2d, rise / 2d)),
        Marking = static profile => [
            new Mark.Trace(ArchProfile.Foot, new(0d, profile.Rise)) { Line = MarkLine.Guide },
            new Mark.Point(new(ArchProfile.Foot.Real / 2d, profile.Rise / 2d)) { Caption = "Turns halfway" },
        ],
    };
    public static readonly ArchType Tented = new(nameof(Tented), ArchFamily.Ogee, "Four hollow arcs rising to a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.75, s_equilateral / 2d), new(-0.25, s_equilateral / 2d)), new ArcTurn.To(new(-0.5, s_equilateral), new(0d, s_equilateral))])) {
        Marking = static profile => [
            new Mark.Trace(ArchProfile.Foot, new(0d, profile.Rise)) { Line = MarkLine.Guide },
            new Mark.Trace(new(-0.5, profile.Rise), new(0.5, profile.Rise)) { Line = MarkLine.Extension, Whole = true },
            new Mark.Trace(new(-0.5, profile.Rise), new(-0.75, profile.Rise / 2d)) { Line = MarkLine.Extension },
            new Mark.Point(new(-0.25, profile.Rise / 2d)) { Caption = "Halfway up the triangle" },
        ],
    };

    // --- [THREE_CENTERED]

    [Display(Name = "Basket Handle")]
    public static readonly ArchType BasketHandle = new(nameof(BasketHandle), ArchFamily.ThreeCentered, "Three 60° arcs rising about a third of the span",
        static (_, _, _) => ArchProfile.Of(StruckArcs.Haunched(ArchProfile.Foot / 2d, new(0d, -s_equilateral / 2d)))) {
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
    [Display(Name = "Pseudo-Elliptical")]
    public static readonly ArchType PseudoElliptical = new(nameof(PseudoElliptical), ArchFamily.ThreeCentered, "Five arcs that follow an ellipse, so every joint has a center",
        static (_, _, rise) => ArchProfile.Of(StruckArcs.FiveCentered(rise))) {
        Rises = Range(new RiseLimit(0.14, MasonryReason.CentersMiss), new RiseLimit(0.5, MasonryReason.HalfEllipse), s_fourth, s_third),
        Start = 1d / 3d,
        Marking = static profile => [
            new Mark.Trace(toSeq(Generate.LinearSpacedMap(61, 0d, 1d,
                t => new Complex(double.CosPi(t) / 2d, profile.Rise * double.SinPi(t))))) { Line = MarkLine.Extension, Whole = true },
        ],
    };

    // --- [FOUR_CENTERED]

    public static readonly ArchType Tudor = new(nameof(Tudor), ArchFamily.FourCentered, "Quarter-span haunches turning into a flat pointed crown",
        static (_, _, rise) => StruckArcs.FourCentered(rise)) {
        FormName = nameof(Tudor),
        Rises = Range(new RiseLimit(0.25, MasonryReason.CrownLevel), new RiseLimit(s_persianProfile.Rise, MasonryReason.PersianPassed),
            (s_square, "Centers on a square"), (s_persianProfile.Rise, "Persian")),
        Start = s_square,
        Pin = s_crowning,
        Marking = static profile => [
            new Mark.Trace(ArchProfile.Foot, -ArchProfile.Foot) { Line = MarkLine.Guide, Whole = true },
            .. profile.Arcs.At(1).Map(static arc => arc.Center).Filter(static center => center.Imaginary > -1.7).Map(static center => Seq<Mark>(
                new Mark.Trace(center.Real, center) { Line = MarkLine.Guide },
                new Mark.Trace(-Complex.Conjugate(center), center) { Line = MarkLine.Guide, Whole = true })).IfNone([]),
        ],
    };
    public static readonly ArchType Persian = new(nameof(Persian), ArchFamily.FourCentered, "Haunches turning 45° into a pointed crown just under half the span",
        static (_, _, _) => s_persianProfile) {
        FormName = nameof(Persian),
        Marking = static _ => [
            new Mark.Trace(SettingOut.Arc(new(0.5, double.Sqrt(0.5)), -double.Pi / 2d, -double.Pi)) { Line = MarkLine.Extension },
            new Mark.Measure(0.5, s_persian) { Caption = "Half the diagonal of the span" },
            new Mark.Angle(0.5 - double.Sqrt(0.5), double.Pi * 3d / 4d, double.Pi),
        ],
    };
    public static readonly ArchType Keel = new(nameof(Keel), ArchFamily.FourCentered, "Flared springing and round arcs meeting in a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.5, 0.25), new(-0.25, 0.25)), new ArcTurn.To(new(0.25, 0.25), StruckArcs.Apex(new(0.25, 0.25), 0.5))])) {
        Marking = static _ => [
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Line = MarkLine.Guide, Whole = true, Caption = "Equilateral" },
            new Mark.Trace(ArchProfile.Foot, new(-0.5, 0.25)) { Line = MarkLine.Extension },
        ],
    };

    // --- [MULTIFOIL]

    public static readonly ArchType Trefoil = new(nameof(Trefoil), ArchFamily.Multifoil, "Three lobes", static (crown, _, _) => StruckArcs.QuarterFoils(crown)) {
        Crowns = s_eitherCrown,
        Marking = static _ => [
            new Mark.Trace(ArchProfile.Foot, -ArchProfile.Foot) { Line = MarkLine.Guide, Whole = true },
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Line = MarkLine.Guide, Whole = true },
        ],
    };
    public static readonly ArchType Quatrefoil = Foiled(nameof(Quatrefoil), "Four lobes with a cusp at the crown", 4);
    public static readonly ArchType Cinquefoil = Foiled(nameof(Cinquefoil), "Five lobes", 5);
    public static readonly ArchType Multifoil = Foiled(nameof(Multifoil), "Variable count of lobes with a cusp at the crown when even", 7,
        "variable number of lobes");

    private static ArchType Foiled(string key, string description, int lobes, Option<string> variable = default)
        => new(key, ArchFamily.Multifoil, description, (crown, count, _) => StruckArcs.Foils(crown, variable.IsSome ? count : lobes)) {
            Crowns = s_eitherCrown, Lobes = variable.Map(_ => lobes), FormName = variable,
            Marking = static profile => SettingOut.FoilCircle(profile),
        };

    // --- [CATENARY]

    public static readonly ArchType Catenary = new(nameof(Catenary), ArchFamily.Catenary, "Curve of a hanging chain, turned over", static (_, _, rise) => new ArchProfile(new ProfileLine.Catenary(rise))) {
        Rises = Range(s_chained, double.PositiveInfinity, (ProfileLine.Catenary.LightestRise, "Least force at the foot"), s_half, s_whole),
        Start = 0.5, Marking = SettingOut.Chain, Pin = static (rise, _) => Some(new Complex(0d, -rise)),
    };
    public static readonly ArchType Parabolic = new(nameof(Parabolic), ArchFamily.Catenary, "Parabola at a chosen rise", static (_, _, rise) => new ArchProfile(new ProfileLine.Parabola(rise))) {
        Rises = Range(s_chained, double.PositiveInfinity, (0.25, "Focus on the springing line"), s_half, s_whole),
        Start = 0.5, Marking = SettingOut.Strings, Pin = static (rise, _) => Some(SettingOut.Focus(rise)),
    };
    public static readonly ArchType Elliptical = new(nameof(Elliptical), ArchFamily.Catenary, "Half ellipse at a chosen rise", static (_, _, rise) => new ArchProfile(new ProfileLine.Ellipse(rise))) {
        Rises = Range(s_chained, double.PositiveInfinity, s_fourth, s_third, (0.5, "Half circle"), s_whole),
        Start = 1d / 3d, Marking = SettingOut.Pins, Pin = static (rise, _) => Some(SettingOut.Pin(rise)),
    };

    // --- [FLAT]

    public static readonly ArchType Flat = new(nameof(Flat), ArchFamily.Flat, "Level soffit of wedge stones leaning on sloped abutments", static (_, _, _) => new ArchProfile(new ProfileLine.Level())) {
        Focus = s_skewback, Rises = Range(new RiseLimit(0d, MasonryReason.StonesHang), 0d, (0d, "Level")),
    };
    [Display(Name = "Cambered Jack")]
    public static readonly ArchType CamberedJack = new(nameof(CamberedJack), ArchFamily.Flat, "Flat arch with a slight rise, so it never looks to sag",
        static (_, _, rise) => new ArchProfile(rise is 0d ? new ProfileLine.Level() : new ProfileLine.Camber(rise))) {
        Focus = s_skewback, Rises = Range(new RiseLimit(0d, MasonryReason.StonesHang), new RiseLimit(1d / 12d, MasonryReason.CamberPassed), (1d / 96d, "Usual camber")),
        Start = 1d / 96d,
    };

    // --- [RISE]

    public Option<RiseRange> Own => Rises.Filter(static range => range.Varies);

    public Option<RiseRange> Reach => Family.Range | Own;

    public ArchType At(double rise)
        => Family.Range.Map(range => {
            double held = range.Nearest(rise);
            return (Family.Types.Find(type => type.Rises.Exists(own => !own.Varies && own.Low.Rise == held)) ||
                Family.Types.Find(type => type.Rises.Exists(own => own.Holds(held)))).IfNone(this);
        }).IfNone(this);
}
