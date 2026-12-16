using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchFamily {
    public static readonly ArchFamily Circular = new(nameof(Circular), 0, "semicircular or segmental") { Joined = true };
    public static readonly ArchFamily Horseshoe = new(nameof(Horseshoe), 0, "round, pointed, or lobed");
    public static readonly ArchFamily Gothic = new(nameof(Gothic), 1, "equilateral, lancet, or drop") { Joined = true };
    public static readonly ArchFamily Ogee = new(nameof(Ogee), 1, "three-centered, four-centered, reverse, or tented");
    [Display(Name = "Three-Centered")]
    public static readonly ArchFamily ThreeCentered = new(nameof(ThreeCentered), 2, "basket handle, depressed, or pseudo-elliptical");
    [Display(Name = "Four-Centered")]
    public static readonly ArchFamily FourCentered = new(nameof(FourCentered), 2, "Tudor, Persian, or keel");
    public static readonly ArchFamily Multifoil = new(nameof(Multifoil), 3, "trefoil, quatrefoil, cinquefoil, or any number of lobes");
    public static readonly ArchFamily Catenary = new(nameof(Catenary), 3, "catenary, parabolic, or elliptical");
    public static readonly ArchFamily Flat = new(nameof(Flat), 3, "flat or cambered jack") { Joined = true };

    public int Group { get; }
    public string Forms { get; }
    [IgnoreMember]
    public bool Joined { get; private init; }

    public string Title => Item.Named(unit, this).Name;

    public Seq<ArchType> Types => toSeq(ArchType.Items).Filter(type => type.Family == this).Strict();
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

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchType {

    // --- [PROPORTIONS]

    private static readonly double s_equilateral = double.Sqrt(3d) / 2d;
    private static readonly Complex s_persian = new(0.5, -double.Sqrt(0.5));
    private static readonly double s_persianRise = ArchProfile.Of(Strokes.Haunched(0.5 - double.Sqrt(0.5), s_persian)).Rise;
    private static readonly double s_square = double.Sqrt(double.Pow(double.Sqrt(0.5) + 0.25, 2d) - 0.0625) - 0.5;
    private static readonly Limit s_halfCircle = Limit.Of(0.5, ArchReason.HalfCirclePassed);
    private static readonly Limit s_chained = Limit.Of(0.05, ArchReason.Sunk);
    private static readonly double s_steepest = (1d + double.Sqrt(2d)) / 2d;
    private static readonly Option<(Limit Low, Limit High)> s_ogee = Between(Limit.Of(0.5, ArchReason.HaunchSinks), Limit.Of(s_steepest, ArchReason.HaunchStraightens));
    private static readonly Seq<ArchCrown> s_eitherCrown = [ArchCrown.Rounded, ArchCrown.Pointed];
    private static readonly Landmark s_fourth = new(0.25, "Quarter of the span");
    private static readonly Landmark s_third = new(1d / 3d, "Third of the span");
    private static readonly Landmark s_half = new(0.5, "Half the span");
    private static readonly Landmark s_whole = new(1d, "High as the span");
    private static readonly Seq<Landmark> s_returns = [new(Returned(1d / 3d), "Returns a third of its radius"), new(Returned(0.5), "Returns half its radius"), s_whole];
    private static readonly Seq<Landmark> s_haunches = [new(0.5, "Haunch turns 90°"), new(s_equilateral, "Haunch turns 60°"), new(s_steepest, "Haunch turns 45°")];

    private static Option<(Limit Low, Limit High)> Between(Limit low, Limit high) => (low, high);

    private static double Segment(double degrees) => double.Tan(double.DegreesToRadians(degrees) / 4d) / 2d;

    private static double Returned(double share) => (1d + share) / (2d * double.Sqrt(1d - share * share));

    private static double PointedRadius(double share) => 2d / 3d / double.Sqrt(1d - share * share);

    private static double PointedReturned(double share) => share * PointedRadius(share) + double.Sqrt(double.Pow(PointedRadius(share), 2d) - 1d / 36d);

    private static double Pointed(double radius) => double.Sqrt(radius - 0.25);

    // --- [CIRCULAR]

    public static readonly ArchType Semicircular = new(nameof(Semicircular), ArchFamily.Circular, "Half circle on the span", static (_, _, _) => ArchProfile.Of(Strokes.Centered(0d, 0.5))) {
        Rises = Between(s_halfCircle, s_halfCircle),
        Start = 0.5,
        Landmarks = [new(0.5, "Half circle")],
    };
    public static readonly ArchType Segmental = new(nameof(Segmental), ArchFamily.Circular, "Circle segment rising less than half the span", static (_, _, rise) => ArchProfile.Of(Strokes.Centered(0d, rise))) {
        Rises = Between(Limit.Of(0.02, ArchReason.Sunk), s_halfCircle),
        Start = Segment(120d),
        Landmarks = [new(Segment(60d), "Sixth of a circle"), new(Segment(90d), "Quarter circle"), new(Segment(120d), "Third of a circle")],
        Construction = static profile => [SettingOut.Opening(profile.Arcs[0])],
    };

    // --- [HORSESHOE]

    public static readonly ArchType Horseshoe = new(nameof(Horseshoe), ArchFamily.Horseshoe, "Circle arc reaching wider than the span", static (_, _, rise) => ArchProfile.Of(Strokes.Centered(0d, rise))) {
        Rises = Between(Limit.Of(0.5, ArchReason.HalfCircleMissed), double.PositiveInfinity),
        Start = Returned(1d / 3d),
        Landmarks = s_returns,
        Construction = static profile => SettingOut.Rest(profile.Arcs[0].Circle),
    };
    [Display(Name = "Pointed Horseshoe")]
    public static readonly ArchType PointedHorseshoe = new(nameof(PointedHorseshoe), ArchFamily.Horseshoe, "Two arcs reaching wider than the span and meeting in a point",
        static (_, _, rise) => ArchProfile.Of(Strokes.Centered(1d / 6d, rise))) {
        Rises = Between(Limit.Of(double.Sqrt(5d / 12d), ArchReason.NothingReturns), double.PositiveInfinity),
        Start = PointedReturned(1d / 3d),
        Landmarks = [new(PointedReturned(1d / 3d), "Returns a third of its radius"), s_whole, new(PointedReturned(0.5), "Returns half its radius")],
        Construction = static profile => SettingOut.Returning(profile.Arcs[0].Circle),
    };
    [Display(Name = "Lobed Horseshoe")]
    public static readonly ArchType LobedHorseshoe = new(nameof(LobedHorseshoe), ArchFamily.Horseshoe, "Horseshoe circle cut into lobes",
        static (_, lobes, rise) => Strokes.Foils(ArchCrown.Rounded, lobes, static centers => centers[^1], double.Atan((rise * rise - 0.25) / rise))) {
        Rises = Between(Limit.Of(0.5, ArchReason.LobeUnfooted), double.PositiveInfinity),
        Start = Returned(1d / 3d),
        Landmarks = s_returns,
        Lobes = 9,
        Construction = static profile => SettingOut.Wheel(profile, double.Tau) + SettingOut.Returned(profile.Arcs[0].Circle),
    };

    // --- [GOTHIC]

    public static readonly ArchType Equilateral = new(nameof(Equilateral), ArchFamily.Gothic, "Two arcs with radius equal to the span", static (_, _, _) => ArchProfile.Of(Strokes.Gothic(s_equilateral))) {
        Rises = Between(s_equilateral, s_equilateral),
        Start = s_equilateral,
        Landmarks = [new(s_equilateral, "Equilateral")],
    };
    public static readonly ArchType Lancet = new(nameof(Lancet), ArchFamily.Gothic, "Pointed arch with radius longer than the span", static (_, _, rise) => ArchProfile.Of(Strokes.Gothic(rise))) {
        Rises = Between(s_equilateral, double.PositiveInfinity),
        Start = Pointed(5d / 4d),
        Landmarks = [s_whole],
        Construction = static profile => SettingOut.Offset(profile.Arcs[0].Center, "Outside"),
    };
    public static readonly ArchType Drop = new(nameof(Drop), ArchFamily.Gothic, "Pointed arch with radius shorter than the span", static (_, _, rise) => ArchProfile.Of(Strokes.Gothic(rise))) {
        Rises = Between(Limit.Of(0.5, ArchReason.HalfCircleMissed), s_equilateral),
        Start = Pointed(4d / 5d),
        Landmarks = [new(Pointed(2d / 3d), "Pointed third"), new(Pointed(4d / 5d), "Pointed fifth")],
        Construction = static profile => SettingOut.Offset(profile.Arcs[0].Center, "Inside"),
    };

    // --- [OGEE]

    [Display(Name = "Three-Centered Ogee")]
    public static readonly ArchType ThreeCenteredOgee = new(nameof(ThreeCenteredOgee), ArchFamily.Ogee, "Half-span haunches turning into hollow arcs that meet in a point",
        static (_, _, rise) => ArchProfile.Of(Strokes.Ogee(rise, 1d / 2d))) {
        Rises = s_ogee, Start = s_equilateral, Landmarks = s_haunches, Construction = SettingOut.TurnedOver,
    };
    [Display(Name = "Four-Centered Ogee")]
    public static readonly ArchType FourCenteredOgee = new(nameof(FourCenteredOgee), ArchFamily.Ogee, "Haunches of a third of the span turning into hollow arcs that meet in a point",
        static (_, _, rise) => ArchProfile.Of(Strokes.Ogee(rise, 1d / 3d))) {
        Rises = s_ogee, Start = s_equilateral, Landmarks = s_haunches, Construction = SettingOut.TurnedOver,
    };
    [Display(Name = "Reverse Ogee")]
    public static readonly ArchType ReverseOgee = new(nameof(ReverseOgee), ArchFamily.Ogee, "Hollow haunches turning into a rounded crown", static (_, _, rise) => ArchProfile.Of(Strokes.ReverseOgee(rise))) {
        Rises = Between(Limit.Of(0.04, ArchReason.Sunk), Limit.Of(0.5, ArchReason.HaunchFolds)),
        Start = 1d / 3d,
        Landmarks = [s_fourth, s_third, new(0.5, "Two quarter circles")],
        Construction = static profile => [
            new Mark.Trace(Strokes.Foot, new(0d, profile.Rise)) { Dash = MarkDash.Drawn },
            new Mark.Point(new(-0.25, profile.Rise / 2d)) { Tone = 1, Caption = "Turns halfway" },
        ],
    };
    public static readonly ArchType Tented = new(nameof(Tented), ArchFamily.Ogee, "Four hollow arcs rising to a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.75, s_equilateral / 2d), new(-0.25, s_equilateral / 2d)), new ArcTurn.To(new(-0.5, s_equilateral), new(0d, s_equilateral))])) {
        Construction = static profile => [
            new Mark.Trace(Strokes.Foot, new(0d, profile.Rise)) { Dash = MarkDash.Drawn },
            new Mark.Trace(new(-0.5, profile.Rise), new(0.5, profile.Rise)) { Dash = MarkDash.RunOn, Whole = true },
            new Mark.Trace(new(-0.5, profile.Rise), new(-0.75, profile.Rise / 2d)) { Dash = MarkDash.RunOn },
            new Mark.Point(new(-0.25, profile.Rise / 2d)) { Caption = "Halfway up the triangle" },
        ],
    };

    // --- [THREE_CENTERED]

    [Display(Name = "Basket Handle")]
    public static readonly ArchType BasketHandle = new(nameof(BasketHandle), ArchFamily.ThreeCentered, "Three 60° arcs rising about a third of the span",
        static (_, _, _) => ArchProfile.Of(Strokes.Haunched(Strokes.Foot / 2d, new(0d, -s_equilateral / 2d)))) {
        Construction = static profile => [
            new Mark.Trace(-0.25, 0.25) { Dash = MarkDash.Drawn, Whole = true },
            SettingOut.Opening(profile.Arcs[1]) with { Tone = 1 },
            new Mark.Angle(-0.25, double.Pi * 2d / 3d, double.Pi) { Tone = 0 },
        ],
    };
    public static readonly ArchType Depressed = new(nameof(Depressed), ArchFamily.ThreeCentered, "Three arcs at a chosen rise below half the span", static (_, _, rise) => ArchProfile.Of(
        rise.AlmostEqualRelative(0.5, 1e-9) ? Strokes.Centered(0d, 0.5) : Strokes.ThreeCentered(rise))) {
        Rises = Between(Limit.Of(0.04, ArchReason.Sunk), Limit.Of(0.5, ArchReason.HalfEllipse)), Start = 1d / 3d, Landmarks = [s_fourth, s_third], Construction = SettingOut.LaidOff,
    };
    [Display(Name = "Pseudo-Elliptical")]
    public static readonly ArchType PseudoElliptical = new(nameof(PseudoElliptical), ArchFamily.ThreeCentered, "Five arcs that follow an ellipse, so every joint has a center", static (_, _, rise) => ArchProfile.Of(Strokes.FiveCentered(rise))) {
        Rises = Between(Limit.Of(0.04, ArchReason.Sunk), Limit.Of(0.5, ArchReason.HalfEllipse)),
        Start = 1d / 3d,
        Landmarks = [s_fourth, s_third],
        Construction = static profile => [
            new Mark.Trace(toSeq(Generate.LinearSpaced(61, 0d, 1d)).Map(t => new Complex(double.CosPi(t) / 2d, profile.Rise * double.SinPi(t))).Strict()) { Dash = MarkDash.RunOn, Whole = true },
        ],
    };

    // --- [FOUR_CENTERED]

    public static readonly ArchType Tudor = new(nameof(Tudor), ArchFamily.FourCentered, "Quarter-span haunches turning into a flat pointed crown", static (_, _, rise) => ArchProfile.Of(Strokes.FourCentered(rise))) {
        Rises = Between(Limit.Of(0.25, ArchReason.CrownLevel), Limit.Of(s_persianRise, ArchReason.PersianPassed)),
        Start = s_square,
        Landmarks = [new(s_square, "Centers on a square"), new(s_persianRise, "Persian")],
        Construction = static profile => [
            new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = MarkDash.Drawn, Whole = true },
            new Mark.Trace(0.25, profile.Arcs[^1].Center) { Dash = MarkDash.Drawn },
            new Mark.Trace(-Complex.Conjugate(profile.Arcs[^1].Center), profile.Arcs[^1].Center) { Dash = MarkDash.Drawn, Whole = true },
        ],
    };
    public static readonly ArchType Persian = new(nameof(Persian), ArchFamily.FourCentered, "Haunches turning 45° into a pointed crown just under half the span",
        static (_, _, _) => ArchProfile.Of(Strokes.Haunched(0.5 - double.Sqrt(0.5), s_persian))) {
        Construction = static _ => [
            new Mark.Trace(SettingOut.Arc(new(0.5, double.Sqrt(0.5)), -double.Pi / 2d, -double.Pi)) { Dash = MarkDash.RunOn },
            new Mark.Measure(0.5, s_persian) { Caption = "Half the diagonal of the span" },
            new Mark.Angle(0.5 - double.Sqrt(0.5), double.Pi * 3d / 4d, double.Pi) { Tone = 0 },
        ],
    };
    public static readonly ArchType Keel = new(nameof(Keel), ArchFamily.FourCentered, "Flared springing and round arcs meeting in a point", static (_, _, _) => ArchProfile.Of([
        new ArcTurn.To(new(-0.5, 0.25), new(-0.25, 0.25)), new ArcTurn.To(new(0.25, 0.25), Strokes.Apex(new(0.25, 0.25), 0.5))])) {
        Construction = static _ => [
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Dash = MarkDash.Drawn, Whole = true, Tone = 1, Caption = "Equilateral" },
            new Mark.Trace(Strokes.Foot, new(-0.5, 0.25)) { Dash = MarkDash.RunOn },
        ],
    };

    // --- [MULTIFOIL]

    public static readonly ArchType Trefoil = new(nameof(Trefoil), ArchFamily.Multifoil, "Three lobes", static (crown, _, _) => Strokes.QuarterFoils(crown)) {
        Crowns = s_eitherCrown,
        Construction = static _ => [
            new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = MarkDash.Drawn, Whole = true },
            new Mark.Trace(new(-0.25, 0.25), new(0.25, 0.25)) { Dash = MarkDash.Drawn, Whole = true },
        ],
    };
    public static readonly ArchType Quatrefoil = new(nameof(Quatrefoil), ArchFamily.Multifoil, "Four lobes with a cusp at the crown", static (crown, _, _) => Strokes.Foils(crown, 4, static centers => centers[^1])) {
        Crowns = s_eitherCrown, Construction = static profile => SettingOut.Wheel(profile, double.Pi),
    };
    public static readonly ArchType Cinquefoil = new(nameof(Cinquefoil), ArchFamily.Multifoil, "Five lobes",
        static (crown, _, _) => Strokes.Foils(crown, 5, centers => crown == ArchCrown.Pointed ? -Complex.Conjugate(centers[^2]) : centers[^1])) {
        Crowns = s_eitherCrown, Construction = static profile => SettingOut.Wheel(profile, double.Pi),
    };
    public static readonly ArchType Multifoil = new(nameof(Multifoil), ArchFamily.Multifoil, "Any number of lobes, a cusp at the crown when even", static (crown, lobes, _) => Strokes.Foils(crown, lobes, static centers => centers[^1])) {
        Crowns = s_eitherCrown, Lobes = 7, Construction = static profile => SettingOut.Wheel(profile, double.Pi),
    };

    // --- [CATENARY]

    public static readonly ArchType Catenary = new(nameof(Catenary), ArchFamily.Catenary, "Curve of a hanging chain, turned over", static (_, _, rise) => Strokes.Catenary(rise)) {
        Rises = Between(s_chained, double.PositiveInfinity), Start = 0.5, Landmarks = [new(Strokes.LightestChain, "Least force at the foot"), s_half, s_whole], Construction = SettingOut.Chain,
    };
    public static readonly ArchType Parabolic = new(nameof(Parabolic), ArchFamily.Catenary, "Parabola at a chosen rise", static (_, _, rise) => Strokes.Parabola(rise)) {
        Rises = Between(s_chained, double.PositiveInfinity), Start = 0.5, Landmarks = [new(0.25, "Focus on the springing line"), s_half, s_whole], Construction = SettingOut.Strings,
    };
    public static readonly ArchType Elliptical = new(nameof(Elliptical), ArchFamily.Catenary, "Half ellipse at a chosen rise", static (_, _, rise) => Strokes.Ellipse(rise)) {
        Rises = Between(s_chained, double.PositiveInfinity), Start = 1d / 3d, Landmarks = [s_fourth, s_third, new(0.5, "Half circle"), s_whole], Construction = SettingOut.Pins,
    };

    // --- [FLAT]

    public static readonly ArchType Flat = new(nameof(Flat), ArchFamily.Flat, "Level soffit of wedge stones leaning on sloped abutments", static (_, _, _) => Strokes.Level) {
        Rises = Between(Limit.Of(0d, ArchReason.StonesHang), 0d), Landmarks = [new(0d, "Level")],
    };
    [Display(Name = "Cambered Jack")]
    public static readonly ArchType CamberedJack = new(nameof(CamberedJack), ArchFamily.Flat, "Flat arch with a slight rise, so it never looks to sag", static (_, _, rise) => rise > 0d ? ArchProfile.Of(Strokes.Centered(0d, rise)) : Strokes.Level) {
        Rises = Between(0d, Limit.Of(1d / 12d, ArchReason.CamberPassed)), Start = 1d / 96d, Landmarks = [new(1d / 96d, "Usual camber")],
    };

    // --- [ROWS]

    public string Title => Item.Named(unit, this).Name;
    public ArchFamily Family { get; }
    public string Help { get; }
    [IgnoreMember]
    public Option<(Limit Low, Limit High)> Rises { get; private init; }
    [IgnoreMember]
    public double Start { get; private init; }
    [IgnoreMember]
    public Seq<Landmark> Landmarks { get; private init; }
    [IgnoreMember]
    public Seq<ArchCrown> Crowns { get; private init; } = [ArchCrown.Rounded];
    [IgnoreMember]
    public Option<int> Lobes { get; private init; }
    [IgnoreMember]
    public Func<ArchProfile, Seq<Mark>> Construction { get; private init; } = static _ => [];

    [UseDelegateFromConstructor]
    public partial ArchProfile Struck(ArchCrown crown, int lobes, double rise);

    // --- [RISE]

    public bool Chosen => Rises.Exists(static ends => ends.Low.At < ends.High.At);

    private Seq<ArchType> Reached => Family.Joined ? toSeq(Family.Types.OrderBy(static type => type.Rises.Map(static ends => ends.Low.At + ends.High.At).IfNone(0d))) : [this];

    public Option<Scale> Reach => Reaching(Reached);

    public Option<Scale> Own => Reaching([this]);

    private static Option<Scale> Reaching(Seq<ArchType> types)
        => (types.Head.Bind(static type => type.Rises), types.Last.Bind(static type => type.Rises)).Apply((first, last) => Scale.Length.Within(first.Low, last.High) with {
            Landmarks = types.Bind(static type => type.Landmarks).Strict(), Signed = true,
        }).As().Filter(static scale => scale.Low.At < scale.High.At);

    public ArchType At(double rise)
        => (Reached.Find(type => type.Rises.Exists(ends => ends.Low.At.Equals(ends.High.At) && rise.AlmostEqual(ends.Low.At, 1e-9)))
                || Reached.Find(type => type.Rises.Exists(ends => rise >= ends.Low.At && rise <= ends.High.At)))
            .IfNone(this);
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchShape {
    public ArchType Type { get; }
    public ArchCrown Crown { get; }
    public int Lobes { get; }
    public double Rise { get; }

    [IgnoreMember]
    public ArchProfile Profile => field ??= Type.Struck(Crown, Lobes, double.Abs(Rise));

    public static ArchShape First(ArchType type) => Create(type, type.Crowns[0], type.Lobes.IfNone(1), type.Start);

    public ArchShape Taking(ArchType type)
        => Create(type, Crown, type.Lobes.Exists(_ => Lobes > 1) ? Lobes : type.Lobes.IfNone(1),
            double.CopySign(type.Rises.Exists(ends => double.Abs(Rise) >= ends.Low.At && double.Abs(Rise) <= ends.High.At) ? double.Abs(Rise) : type.Start, Rise));

    public ArchShape Risen(double rise) => Create(Type.At(double.Abs(rise)), Crown, Lobes, rise);

    public ArchShape Crowned(ArchCrown crown) => Create(Type, crown, Lobes, Rise);

    public ArchShape Lobed(int lobes) => Create(Type, Crown, lobes, Rise);

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref ArchType type, ref ArchCrown crown, ref int lobes, ref double rise) {
        (ArchType struck, ArchCrown topped, int cut, double size) = (type, type.Crowns.Find(crown.Equals).IfNone(type.Crowns[0]), type.Lobes.IsSome ? int.Max(lobes, 2) : 1, double.Abs(rise));
        (crown, lobes, rise) = (topped, cut, double.CopySign(struck.Rises.Map(ends => double.Clamp(size, ends.Low, ends.High)).IfNone(() => struck.Struck(topped, cut, 0d).Rise), rise));
    }
}
