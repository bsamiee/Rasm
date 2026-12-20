using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchType {

    // --- [PROPORTIONS]

    private static readonly double s_equilateral = double.Sqrt(3d) / 2d;
    private static readonly Complex s_persian = new(0.5, -double.Sqrt(0.5));
    private static readonly ArchProfile s_persianProfile = ArchProfile.Of(Strokes.Haunched(s_persian.Real + s_persian.Imaginary, s_persian));
    private static readonly double s_square = double.Sqrt(double.Pow(double.Sqrt(0.5) + 0.25, 2d) - 0.0625) - 0.5;
    private static readonly Limit s_halfCircle = Limit.Of(0.5, ArchReason.HalfCirclePassed);
    private static readonly Limit s_chained = Limit.Of(0.05, ArchReason.Sunk);
    private static readonly double s_steepest = (1d + double.Sqrt(2d)) / 2d;
    private static readonly Seq<ArchCrown> s_eitherCrown = [ArchCrown.Rounded, ArchCrown.Pointed];
    private static readonly Landmark s_fourth = new(0.25, "Quarter of the span");
    private static readonly Landmark s_third = new(1d / 3d, "Third of the span");
    private static readonly Landmark s_half = new(0.5, "Half the span");
    private static readonly Landmark s_whole = new(1d, "High as the span");
    private static Seq<Landmark> Returns(double offset)
        => [new(Returned(1d / 3d, offset), "Returns a third of its radius"), new(Returned(0.5d, offset), "Returns half its radius"), s_whole];
    private static readonly Scale s_ogee = Range(Limit.Of(0.5, ArchReason.HaunchSinks), Limit.Of(s_steepest, ArchReason.HaunchStraightens),
        new(0.5, "Haunch turns 90°"), new(s_equilateral, "Haunch turns 60°"), new(s_steepest, "Haunch turns 45°"));

    private static Scale Range(Limit low, Limit high, params Seq<Landmark> places) => Scale.Length.Within(low, high) with { Signed = true, Landmarks = places };

    private static readonly Func<double, Complex> s_skewback = static slope => new(0d, -double.Tan(slope) / 2d);

    private static readonly Func<double, Func<ArchProfile>, Option<Complex>> s_crowning = static (_, profile) => profile().Arcs.At(1).Map(static arc => arc.Center);

    private static double Segment(double degrees) => double.Tan(double.DegreesToRadians(degrees) / 4d) / 2d;

    private static double Returned(double share, double offset = 0d) {
        double radius = (0.5 + offset) / double.Sqrt(1d - share * share);
        return share * radius + double.Sqrt((radius - offset) * (radius + offset));
    }

    private static double Pointed(double radius) => double.Sqrt(radius - 0.25);

    // --- [CIRCULAR]

    public static readonly ArchType Semicircular = new(nameof(Semicircular), ArchFamily.Circular, "Half circle on the span",
        static (_, _, _) => ArchProfile.Of(Strokes.Centered(0d, 0.5))) {
        Rises = Range(s_halfCircle, s_halfCircle, new Landmark(0.5, "Half circle")),
        Start = 0.5,
    };
    public static readonly ArchType Segmental = new(nameof(Segmental), ArchFamily.Circular, "Circle segment rising less than half the span",
        static (_, _, rise) => ArchProfile.Of(Strokes.Centered(0d, rise))) {
        Rises = Range(Limit.Of(0.02, ArchReason.Sunk), s_halfCircle,
            new(Segment(60d), "Sixth of a circle"), new(Segment(90d), "Quarter circle"), new(Segment(120d), "Third of a circle")),
        Start = Segment(120d),
        Construction = static profile => [SettingOut.Opening(profile.Arcs[0])],
    };

    // --- [HORSESHOE]

    public static readonly ArchType Horseshoe = new(nameof(Horseshoe), ArchFamily.Horseshoe, "Circle arc reaching wider than the span",
        static (_, _, rise) => ArchProfile.Of(Strokes.Centered(0d, rise))) {
        FormName = "round",
        Rises = Range(Limit.Of(0.5, ArchReason.HalfCircleMissed), double.PositiveInfinity, Returns(0d)),
        Start = Returned(1d / 3d),
        Construction = static profile => SettingOut.Horseshoe(profile.Arcs[0].Circle),
    };
    [Display(Name = "Pointed Horseshoe")]
    public static readonly ArchType PointedHorseshoe = new(nameof(PointedHorseshoe), ArchFamily.Horseshoe, "Two arcs reaching wider than the span and meeting in a point",
        static (_, _, rise) => ArchProfile.Of(Strokes.Centered(1d / 6d, rise))) {
        FormName = "pointed",
        Rises = Range(Limit.Of(double.Sqrt(5d / 12d), ArchReason.NothingReturns), double.PositiveInfinity, Returns(1d / 6d)),
        Start = Returned(1d / 3d, 1d / 6d),
        Construction = static profile => SettingOut.Horseshoe(profile.Arcs[0].Circle, pointed: true),
    };
    [Display(Name = "Lobed Horseshoe")]
    public static readonly ArchType LobedHorseshoe = new(nameof(LobedHorseshoe), ArchFamily.Horseshoe, "Horseshoe circle cut into lobes",
        static (_, lobes, rise) => Strokes.Foils(ArchCrown.Rounded, lobes, rise - 0.25 / rise)) {
        FormName = "lobed",
        Rises = Range(Limit.Of(0.5, ArchReason.LobeUnfooted), double.PositiveInfinity, Returns(0d)),
        Start = Returned(1d / 3d),
        Lobes = 9,
        Construction = static profile => SettingOut.Wheel(profile, double.Tau) + SettingOut.Returned(profile.Arcs[0].Circle),
    };

    // --- [GOTHIC]

    public static readonly ArchType Equilateral = new(nameof(Equilateral), ArchFamily.Gothic, "Two arcs with radius equal to the span",
        static (_, _, _) => ArchProfile.Of(Strokes.Gothic(s_equilateral))) {
        Rises = Range(s_equilateral, s_equilateral, new Landmark(s_equilateral, "Equilateral")),
        Start = s_equilateral,
    };
    public static readonly ArchType Lancet = new(nameof(Lancet), ArchFamily.Gothic, "Pointed arch with radius longer than the span",
        static (_, _, rise) => ArchProfile.Of(Strokes.Gothic(rise))) {
        Rises = Range(Limit.Of(s_equilateral, ArchReason.ShortOfEquilateral), double.PositiveInfinity, s_whole),
        Start = Pointed(5d / 4d),
        Construction = static profile => SettingOut.Offset(profile.Arcs[0], "Outside"),
    };
    public static readonly ArchType Drop = new(nameof(Drop), ArchFamily.Gothic, "Pointed arch with radius shorter than the span",
        static (_, _, rise) => ArchProfile.Of(Strokes.Gothic(rise))) {
        Rises = Range(Limit.Of(0.5, ArchReason.HalfCircleMissed), Limit.Of(s_equilateral, ArchReason.PastEquilateral),
            new(Pointed(2d / 3d), "Pointed third"), new(Pointed(4d / 5d), "Pointed fifth")),
        Start = Pointed(4d / 5d),
        Construction = static profile => SettingOut.Offset(profile.Arcs[0], "Inside"),
    };

    // --- [OGEE]

    [Display(Name = "Three-Centered Ogee")]
    public static readonly ArchType ThreeCenteredOgee = Ogee(nameof(ThreeCenteredOgee), "three-centered", 1d / 2d,
        "Half-span haunches turning into hollow arcs that meet in a point");
    [Display(Name = "Four-Centered Ogee")]
    public static readonly ArchType FourCenteredOgee = Ogee(nameof(FourCenteredOgee), "four-centered", 1d / 3d,
        "Haunches of a third of the span turning into hollow arcs that meet in a point");

    private static ArchType Ogee(string key, string form, double haunch, string description)
        => new(key, ArchFamily.Ogee, description, (_, _, rise) => ArchProfile.Of(Strokes.Ogee(rise, haunch))) {
            FormName = form, Rises = s_ogee, Start = s_equilateral, Construction = SettingOut.TurnedOver, Pin = s_crowning,
        };

    [Display(Name = "Reverse Ogee")]
    public static readonly ArchType ReverseOgee = new(nameof(ReverseOgee), ArchFamily.Ogee, "Hollow haunches turning into a rounded crown",
        static (_, _, rise) => ArchProfile.Of(Strokes.ReverseOgee(rise))) {
        FormName = "reverse",
        Rises = Range(Limit.Of(0.04, ArchReason.Sunk), Limit.Of(0.5, ArchReason.HaunchFolds), s_fourth, s_third, new(0.5, "Two quarter circles")),
        Start = 1d / 3d,
        Pin = static (rise, _) => Some(new Complex(Strokes.Foot.Real / 2d, rise / 2d)),
        Construction = static profile => [
            new Mark.Trace(Strokes.Foot, new(0d, profile.Rise)) { Dash = Mark.Drawn },
            new Mark.Point(new(Strokes.Foot.Real / 2d, profile.Rise / 2d)) { Caption = "Turns halfway" },
        ],
    };
    public static readonly ArchType Tented = new(nameof(Tented), ArchFamily.Ogee, "Four hollow arcs rising to a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.75, s_equilateral / 2d), new(-0.25, s_equilateral / 2d)), new ArcTurn.To(new(-0.5, s_equilateral), new(0d, s_equilateral))])) {
        Construction = static profile => [
            new Mark.Trace(Strokes.Foot, new(0d, profile.Rise)) { Dash = Mark.Drawn },
            new Mark.Trace(new(-0.5, profile.Rise), new(0.5, profile.Rise)) { Dash = Mark.RunOn, Whole = true },
            new Mark.Trace(new(-0.5, profile.Rise), new(-0.75, profile.Rise / 2d)) { Dash = Mark.RunOn },
            new Mark.Point(new(-0.25, profile.Rise / 2d)) { Caption = "Halfway up the triangle" },
        ],
    };

    // --- [THREE_CENTERED]

    [Display(Name = "Basket Handle")]
    public static readonly ArchType BasketHandle = new(nameof(BasketHandle), ArchFamily.ThreeCentered, "Three 60° arcs rising about a third of the span",
        static (_, _, _) => ArchProfile.Of(Strokes.Haunched(Strokes.Foot / 2d, new(0d, -s_equilateral / 2d)))) {
        Construction = static profile => [
            new Mark.Trace(-0.25, 0.25) { Dash = Mark.Drawn, Whole = true },
            SettingOut.Opening(profile.Arcs[1]),
            new Mark.Angle(-0.25, double.Pi * 2d / 3d, double.Pi),
        ],
    };
    public static readonly ArchType Depressed = new(nameof(Depressed), ArchFamily.ThreeCentered, "Three arcs at a chosen rise below half the span",
        static (_, _, rise) => ArchProfile.Of(
        rise.AlmostEqualRelative(0.5, ArchProfile.Tolerance) ? Strokes.Centered(0d, 0.5) : Strokes.ThreeCentered(rise))) {
        Rises = Range(Limit.Of(0.04, ArchReason.Sunk), Limit.Of(0.5, ArchReason.HalfEllipse), s_fourth, s_third),
        Start = 1d / 3d, Construction = SettingOut.LaidOff,
    };
    [Display(Name = "Pseudo-Elliptical")]
    public static readonly ArchType PseudoElliptical = new(nameof(PseudoElliptical), ArchFamily.ThreeCentered, "Five arcs that follow an ellipse, so every joint has a center",
        static (_, _, rise) => ArchProfile.Of(Strokes.FiveCentered(rise))) {
        Rises = Range(Limit.Of(0.14, ArchReason.CentersMiss), Limit.Of(0.5, ArchReason.HalfEllipse), s_fourth, s_third),
        Start = 1d / 3d,
        Construction = static profile => [
            new Mark.Trace(toSeq(Generate.LinearSpacedMap(61, 0d, 1d,
                t => new Complex(double.CosPi(t) / 2d, profile.Rise * double.SinPi(t))))) { Dash = Mark.RunOn, Whole = true },
        ],
    };

    // --- [FOUR_CENTERED]

    public static readonly ArchType Tudor = new(nameof(Tudor), ArchFamily.FourCentered, "Quarter-span haunches turning into a flat pointed crown",
        static (_, _, rise) => Strokes.FourCentered(rise)) {
        FormName = nameof(Tudor),
        Rises = Range(Limit.Of(0.25, ArchReason.CrownLevel), Limit.Of(s_persianProfile.Rise, ArchReason.PersianPassed),
            new(s_square, "Centers on a square"), new(s_persianProfile.Rise, "Persian")),
        Start = s_square,
        Pin = s_crowning,
        Construction = static profile => [
            new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = Mark.Drawn, Whole = true },
            .. profile.Arcs.At(1).Map(static arc => arc.Center).Filter(static center => center.Imaginary > -1.7).Map(static center => Seq<Mark>(
                new Mark.Trace(center.Real, center) { Dash = Mark.Drawn },
                new Mark.Trace(-Complex.Conjugate(center), center) { Dash = Mark.Drawn, Whole = true })).IfNone([]),
        ],
    };
    public static readonly ArchType Persian = new(nameof(Persian), ArchFamily.FourCentered, "Haunches turning 45° into a pointed crown just under half the span",
        static (_, _, _) => s_persianProfile) {
        FormName = nameof(Persian),
        Construction = static _ => [
            new Mark.Trace(SettingOut.Arc(new(0.5, double.Sqrt(0.5)), -double.Pi / 2d, -double.Pi)) { Dash = Mark.RunOn },
            new Mark.Measure(0.5, s_persian) { Caption = "Half the diagonal of the span" },
            new Mark.Angle(0.5 - double.Sqrt(0.5), double.Pi * 3d / 4d, double.Pi),
        ],
    };
    public static readonly ArchType Keel = new(nameof(Keel), ArchFamily.FourCentered, "Flared springing and round arcs meeting in a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.5, 0.25), new(-0.25, 0.25)), new ArcTurn.To(new(0.25, 0.25), Strokes.Apex(new(0.25, 0.25), 0.5))])) {
        Construction = static _ => [
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Dash = Mark.Drawn, Whole = true, Caption = "Equilateral" },
            new Mark.Trace(Strokes.Foot, new(-0.5, 0.25)) { Dash = Mark.RunOn },
        ],
    };

    // --- [MULTIFOIL]

    public static readonly ArchType Trefoil = new(nameof(Trefoil), ArchFamily.Multifoil, "Three lobes", static (crown, _, _) => Strokes.QuarterFoils(crown)) {
        Crowns = s_eitherCrown,
        Construction = static _ => [
            new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = Mark.Drawn, Whole = true },
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Dash = Mark.Drawn, Whole = true },
        ],
    };
    public static readonly ArchType Quatrefoil = Foiled(nameof(Quatrefoil), "Four lobes with a cusp at the crown", 4);
    public static readonly ArchType Cinquefoil = Foiled(nameof(Cinquefoil), "Five lobes", 5);
    public static readonly ArchType Multifoil = Foiled(nameof(Multifoil), "Variable count of lobes with a cusp at the crown when even", 7,
        "variable number of lobes");

    private static ArchType Foiled(string key, string description, int lobes, Option<string> variable = default)
        => new(key, ArchFamily.Multifoil, description, (crown, count, _) => Strokes.Foils(crown, variable.IsSome ? count : lobes)) {
            Crowns = s_eitherCrown, Lobes = variable.Map(_ => lobes), FormName = variable,
            Construction = static profile => SettingOut.Wheel(profile),
        };

    // --- [CATENARY]

    public static readonly ArchType Catenary = new(nameof(Catenary), ArchFamily.Catenary, "Curve of a hanging chain, turned over", static (_, _, rise) => Strokes.Catenary(rise)) {
        Rises = Range(s_chained, double.PositiveInfinity, new(Strokes.LightestChain, "Least force at the foot"), s_half, s_whole),
        Start = 0.5, Construction = SettingOut.Chain, Pin = static (rise, _) => Some(new Complex(0d, -rise)),
    };
    public static readonly ArchType Parabolic = new(nameof(Parabolic), ArchFamily.Catenary, "Parabola at a chosen rise", static (_, _, rise) => Strokes.Parabola(rise)) {
        Rises = Range(s_chained, double.PositiveInfinity, new(0.25, "Focus on the springing line"), s_half, s_whole),
        Start = 0.5, Construction = SettingOut.Strings, Pin = static (rise, _) => Some(SettingOut.Focus(rise)),
    };
    public static readonly ArchType Elliptical = new(nameof(Elliptical), ArchFamily.Catenary, "Half ellipse at a chosen rise", static (_, _, rise) => Strokes.Ellipse(rise)) {
        Rises = Range(s_chained, double.PositiveInfinity, s_fourth, s_third, new(0.5, "Half circle"), s_whole),
        Start = 1d / 3d, Construction = SettingOut.Pins, Pin = static (rise, _) => Some(SettingOut.Pin(rise)),
    };

    // --- [FLAT]

    public static readonly ArchType Flat = new(nameof(Flat), ArchFamily.Flat, "Level soffit of wedge stones leaning on sloped abutments", static (_, _, _) => Strokes.Level) {
        Focus = s_skewback, Rises = Range(Limit.Of(0d, ArchReason.StonesHang), 0d, new Landmark(0d, "Level")),
    };
    [Display(Name = "Cambered Jack")]
    public static readonly ArchType CamberedJack = new(nameof(CamberedJack), ArchFamily.Flat, "Flat arch with a slight rise, so it never looks to sag",
        static (_, _, rise) => rise is 0d ? Strokes.Level : ArchProfile.Of(Strokes.Centered(0d, rise))) {
        Focus = s_skewback, Rises = Range(Limit.Of(0d, ArchReason.StonesHang), Limit.Of(1d / 12d, ArchReason.CamberPassed), new Landmark(1d / 96d, "Usual camber")),
        Start = 1d / 96d,
    };

    // --- [ROWS]

    public string Title => Item.Named(unit, this).Name;
    public ArchFamily Family { get; }
    public string Help { get; }
    [IgnoreMember]
    public string Form => FormName.IfNone(() => System.Globalization.CultureInfo.CurrentCulture.TextInfo.ToLower(Title));
    [IgnoreMember]
    private Option<string> FormName { get; init; }
    [IgnoreMember]
    public Option<Scale> Rises { get; private init; }
    [IgnoreMember]
    public double Start { get; private init; }
    [IgnoreMember]
    public Option<Func<double, Complex>> Focus { get; private init; }
    [IgnoreMember]
    public Seq<ArchCrown> Crowns { get; private init; } = [ArchCrown.Rounded];
    [IgnoreMember]
    public Option<int> Lobes { get; private init; }
    [IgnoreMember]
    public Func<ArchProfile, Seq<Mark>> Construction { get; private init; } = static _ => [];
    [IgnoreMember]
    public Func<double, Func<ArchProfile>, Option<Complex>> Pin { get; private init; } = static (_, profile) => profile().Arcs.Head.Map(static arc => arc.Center);

    [UseDelegateFromConstructor]
    public partial ArchProfile Struck(ArchCrown crown, int lobes, double rise);

    // --- [RISE]

    public Option<Scale> Own => Rises.Filter(static scale => scale.Low.At < scale.High.At);

    public Option<Scale> Reach => Family.Range | Own;

    public ArchType At(double rise)
        => Family.Range.Map(range => {
            double held = range.Nearest(rise).At;
            return (Family.Types.Find(type => type.Rises.Exists(scale => scale.Low.At == held && scale.High.At == held)) ||
                Family.Types.Find(type => type.Rises.Exists(scale => scale.Low.At <= held && held <= scale.High.At))).IfNone(this);
        }).IfNone(this);
}
