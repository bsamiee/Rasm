using MathNet.Numerics.RootFinding;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Media;
using Rasm.Presentation.Typography;
using SkiaSharp;
using SuperLinq;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Presentation.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SolvedTheme {

    // --- [SERIES]

    private static readonly Seq<Unicolour> s_categorical = Seq("#0072B2", "#E69F00", "#009E73", "#CC79A7",
        "#56B4E9", "#D55E00", "#F0E442", "#999999").Map(static hex => new Unicolour(hex)).Strict();

    // --- [SOLVED]

    internal SolvedTheme(Theme theme, HostAppearance host, (double Strong, double Soft, double Mark) floors, HashMap<TypeRole, SolvedType> types, float stem) {
        (Theme, Host, Floors, Types, Stem) = (theme, host, floors, types, stem);
        Surface = SurfaceOver(theme.Palette.Ground, theme.Palette.Ink);
        Surfaces = toHashMap(toSeq(Tier.Items).Bind(tier => {
            TierStyle style = Tiered(tier);
            return style.Surface.ToSeq().Map(color => ((Tier: tier, Light: false), SurfaceOver(color, theme.Palette.Ink)))
                + style.LightSurface.ToSeq().Map(color => ((Tier: tier, Light: true), SurfaceOver(color, host.Palette.Ink)));
        }));
        Control = theme.Metrics.Control;
        Motion = theme.Motion.Lower(host.Choices.Contains(DisplayChoice.LessMotion) switch {
            true => MotionLevel.Less,
            false => MotionLevel.Full,
        });
        Timing = theme.Timing.At(Motion);
        Sheet = StyleSheet.For(theme.Icons)
            .Combine(new StyleSheet(toHashMap(toSeq(Tier.Items).Map(held => (held.Role, new ViewStyle { Lengths = [(StyleLength.Inset, Tiered(held).Inset)] })))))
            .Combine(theme.Rules);
        double luminance = Surface.Ground.RelativeLuminance;
        Unicolour accent = PaneColors.Raised(theme.Palette.Accent, (luminance, luminance), floors.Mark, theme.Palette.Gamut).Shade;
        Seq<Unicolour> hues = s_categorical.Map(colour => new Unicolour(theme.Palette.Gamut, ColourSpace.Oklch, colour.Rgb.Byte255 switch {
            { R: var red, G: var green, B: var blue } when red == green && green == blue => (accent.Oklch.L, 0d, 0d),
            _ => (accent.Oklch.L, accent.Oklch.C, colour.Oklch.H),
        }).MapToRgbGamut()).Strict();
        Ordered = Arranged(hues.Take(1), hues.Skip(1));

        (Unicolour, HashMap<Ink, Unicolour>, HashMap<StyleState, double>) SurfaceOver(Unicolour color, Unicolour ink) {
            Unicolour mapped = color.ConvertToConfiguration(theme.Palette.Gamut).MapToRgbGamut().WithAlpha(1d);
            HashMap<Ink, Unicolour> levels = theme.InksOver(ink, mapped, floors);
            return (mapped, levels, theme.FillsOver(levels[Ink.Strong], mapped));
        }
    }

    public Theme Theme { get; }
    public HostAppearance Host { get; }
    public float Control { get; }
    public float Stem { get; }
    public bool Dark => Theme.Palette.Dark;
    public MotionLevel Motion { get; }
    public Timing Timing { get; }
    internal StyleSheet Sheet { get; }

    private (double Strong, double Soft, double Mark) Floors { get; }
    private (Unicolour Ground, HashMap<Ink, Unicolour> Inks, HashMap<StyleState, double> Fills) Surface { get; }
    private HashMap<(Tier Tier, bool Light), (Unicolour Ground, HashMap<Ink, Unicolour> Inks, HashMap<StyleState, double> Fills)> Surfaces { get; }
    private HashMap<TypeRole, SolvedType> Types { get; }
    private Seq<Unicolour> Ordered { get; }

    // --- [VALUES]

    public float Points(Metric length)
        => length switch {
            Metric.Gaps { Gap: var gap, Times: var times } => Theme.Metrics.Points(gap) * times,
            Metric.Controls { Times: var times } => Control * times,
            Metric.Icons { Times: var times } => Control * (float)Theme.Metrics.Icon * times,
            Metric.Stems { Times: var times } => Stem * times,
            Metric.Points { Value: var value } => value,
        };

    public SolvedType Typed(TypeRole role) => Types[role];

    public TierStyle Tiered(Tier tier)
        => Theme.Tiers.Find(tier).IfNone(() => TierStyle.Standard[tier]) switch {
            var style when Host.Choices.Contains(DisplayChoice.LessTransparency) => style with { Backdrop = new Backdrop.Solid() },
            var style => style,
        };

    public Seq<Unicolour> Series(int count) => toSeq(Ordered.AsEnumerable().Repeat().Take(count)).Strict();

    // --- [PANES]

    public PaneColors Over(Tier tier, Option<(float Darkest, float Lightest)> beneath) {
        TierStyle style = Tiered(tier);
        bool panel = tier == Tier.Panel;
        bool light = !panel && !Host.Palette.Dark && style.LightSurface.IsSome && beneath.Exists(pair => pair.Darkest >= style.LightThreshold);
        Configuration gamut = Theme.Palette.Gamut;
        (Unicolour ground, HashMap<Ink, Unicolour> inks, HashMap<StyleState, double> fills) = Surfaces.Find((tier, light)).IfNone(Surface);
        double surface = ground.RelativeLuminance;
        (double darkest, double lightest) = beneath.Match(
            Some: static pair => (double.Clamp(pair.Darkest, 0d, 1d), double.Clamp(pair.Lightest, 0d, 1d)),
            None: () => (surface, surface));
        double least = (float)style.Least;
        double most = (float)style.Most;
        double ink = inks[Ink.Strong].RelativeLuminance;
        double opacity = (panel, style.Backdrop, beneath.IsSome, light ? style.LightOpacity.ToNullable() : null) switch {
            (_, Backdrop.Solid, _, _) or (true, Backdrop.Blur or Backdrop.Glass, _, _) => 1d,
            (false, Backdrop.Blur or Backdrop.Glass, false, _) => most,
            (false, Backdrop.Blur or Backdrop.Glass, true, Fraction lit) => double.Clamp((float)lit, least, most),
            (false, Backdrop.Blur or Backdrop.Glass, true, null) when Margin(least) >= 0d => least,
            (false, Backdrop.Blur or Backdrop.Glass, true, null) when Margin(most) < 0d => most,
            (false, Backdrop.Blur or Backdrop.Glass, true, null) => PaneColors.Passing(Margin, least, most).IfNone(most),
        };
        (double Darkest, double Lightest) grounds = Composite(opacity);
        double accentFloor = style.AccentFloor.IfNone(Floors.Mark);
        double reference = style.MarkSurface.IfNone(() => ground.RelativeLuminance < ink ? ground : inks[Ink.Strong]).RelativeLuminance;
        return new PaneColors(ground, Fraction.Clamped((float)opacity),
            inks.Map((level, shade) => level == Ink.Faint ? shade
                : PaneColors.Raised(shade, grounds,
                    level.Map(strong: Floors.Strong, soft: Floors.Soft, mark: Floors.Mark, faint: 1d), gamut).Shade),
            PaneColors.Raised(Theme.Palette.Accent, grounds, accentFloor, gamut).Shade,
            PaneColors.Raised(Theme.Palette.Accent, (reference, reference), style.MarkFloor.IfNone(Floors.Strong), gamut).Shade,
            fills, gamut, grounds, accentFloor);

        (double, double) Composite(double alpha) => (double.Lerp(darkest, surface, alpha), double.Lerp(lightest, surface, alpha));
        double Margin(double alpha) => PaneColors.Contrast(ink, Composite(alpha)) - Floors.Soft;
    }

    private static Seq<Unicolour> Arranged(Seq<Unicolour> chosen, Seq<Unicolour> left)
        => (from last in chosen.Last
            from next in toSeq(left.OrderByDescending(candidate => last.Difference(candidate, DeltaE.Ok)
                + Enum.GetValues<Cvd>().Sum(cvd => last.Simulate(cvd, 1d).Difference(candidate.Simulate(cvd, 1d), DeltaE.Ok)))).Head
            select Arranged(chosen.Add(next), left.Filter(held => !ReferenceEquals(held, next))))
            .IfNone(chosen);
}

public sealed record SolvedType(TextFace Face, float Size, Ink Ink, float Tracking, TextCase Case, bool Tabular) {
    internal Fin<float> Stem(Shaping shaping)
        => Face.Family.ToFin(Fault.Of(PresentationReason.Missing, Face)).Bind(family =>
            Measured(shaping).ToFin(Fault.Of(PresentationReason.Missing, family)));

    private Option<float> Measured(Shaping shaping) {
        TextStyle style = Typesetting.Face(shaping, Face, Size, Tracking);
        using SKFont font = new(shaping.Instance(shaping.Typeface(style), style), style.FontSize);
        using SKPath? outline = font.GetGlyph('l') is > 0 and var stem ? font.GetGlyphPath(stem) : null;
        return (Optional(outline).Map(static path => path.TightBounds.Width) || Optional(font.Metrics.UnderlineThickness))
            .Filter(static width => width is > 0f and < float.PositiveInfinity);
    }
}

public sealed record PaneColors {

    // --- [SEARCH]

    private const double Accuracy = 1e-6;
    private const int Iterations = 100;

    // --- [SOLVED]

    internal PaneColors(Unicolour ground, Fraction opacity, HashMap<Ink, Unicolour> inks, Unicolour accent, Unicolour mark,
        HashMap<StyleState, double> fills, Configuration gamut, (double Darkest, double Lightest) grounds, double accentFloor)
        => (Ground, Opacity, Inks, Accent, Mark, Fills, Gamut, Grounds, AccentFloor) = (ground, opacity, inks, accent, mark, fills, gamut, grounds, accentFloor);

    private (double Darkest, double Lightest) Grounds { get; }
    private double AccentFloor { get; }
    public Unicolour Ground { get; }
    public Fraction Opacity { get; }

    private HashMap<Ink, Unicolour> Inks { get; }
    public Unicolour Accent { get; }
    public Unicolour Mark { get; }
    internal bool Dark => Inks[Ink.Strong].RelativeLuminance > (Grounds.Darkest + Grounds.Lightest) / 2d;
    private HashMap<StyleState, double> Fills { get; }
    private Configuration Gamut { get; }

    // --- [COLORS]

    public Unicolour Inked(Ink ink) => Inks[ink];

    public Unicolour Hued(Angle hue) => Raised(new Unicolour(Gamut, ColourSpace.Oklch, Accent.Oklch.L, Accent.Oklch.C, hue.Degrees), Grounds, AccentFloor, Gamut).Shade;

    public Unicolour Fill(StyleState tone) => Inks[Ink.Strong].WithAlpha(Fills.Find(tone).IfNone(() => Fills[StyleState.Rest]));

    public Unicolour On(Unicolour fill)
        => (Inks[Ink.Strong].Contrast(fill) - Ground.Contrast(fill)) switch {
            >= 0d => Inks[Ink.Strong],
            _ => Ground,
        };

    internal static double Contrast(double ink, (double Darkest, double Lightest) grounds) {
        double nearest = double.Clamp(ink, grounds.Darkest, grounds.Lightest);
        return (double.Max(nearest, ink) + 0.05d) / (double.Min(nearest, ink) + 0.05d);
    }

    internal static (Unicolour Shade, double Reached) Raised(Unicolour color, (double Darkest, double Lightest) grounds, double ratio, Configuration gamut) {
        Unicolour held = color.ConvertToConfiguration(gamut).MapToRgbGamut();
        double reached = Contrast(held.RelativeLuminance, grounds);
        return reached >= ratio ? (held, reached) : Adjusted();

        (Unicolour, double) Adjusted() {
            double black = Contrast(0d, grounds);
            double white = Contrast(1d, grounds);
            double end = (black >= ratio, white >= ratio) switch {
                (true, true) => held.RelativeLuminance < (grounds.Darkest + grounds.Lightest) / 2d ? 0d : 1d,
                _ => black > white ? 0d : 1d,
            };
            Unicolour Lit(double lightness) => new Unicolour(gamut, ColourSpace.Oklch, lightness, held.Oklch.C, held.Oklch.H, held.Alpha.A).MapToRgbGamut();
            double Margin(double lightness) => Contrast(Lit(lightness).RelativeLuminance, grounds) - ratio;
            Unicolour shade = Lit(Passing(Margin, held.Oklch.L, end).IfNone(end));
            return (shade, Contrast(shade.RelativeLuminance, grounds));
        }
    }

    internal static Option<double> Passing(Func<double, double> margin, double failing, double passing)
        => Brent.TryFindRoot(margin, double.Min(failing, passing), double.Max(failing, passing), Accuracy, Iterations, out double root)
            ? Some(double.Clamp(root + double.CopySign(Accuracy, passing - failing), double.Min(failing, passing), double.Max(failing, passing)))
            : None;
}
