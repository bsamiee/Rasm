using MathNet.Numerics.RootFinding;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SolvedTheme {

    // --- [SERIES]

    private static readonly Seq<Unicolour> s_categorical = Seq("#0072B2", "#E69F00", "#009E73", "#CC79A7", "#56B4E9", "#D55E00", "#F0E442", "#999999").Map(static hex => new Unicolour(hex)).Strict();

    // --- [SOLVED]

    internal SolvedTheme(Theme theme, HostAppearance host, (double Strong, double Soft, double Mark) floors, Unicolour ground, HashMap<Ink, Unicolour> inks, Unicolour accent,
        (double Rest, double Hover, double Press) fills, HashMap<TypeRole, SolvedType> types, float stem) {
        (Theme, Host, Floors, Ground, Inks, Accent, Types, Stem) = (theme, host, floors, ground, inks, accent, types, stem);
        Fills = [(StyleState.Rest, fills.Rest), (StyleState.Hovered, fills.Hover), (StyleState.Pressed, fills.Press), (StyleState.Dragged, fills.Press), (StyleState.Disabled, 0d)];
        Control = theme.Metrics.Control;
        Motion = theme.Motion.Lower(host.Choices.Contains(DisplayChoice.LessMotion) switch {
            true => MotionLevel.Less,
            false => MotionLevel.Full,
        });
        Timing = (theme.Timing with { Repeat = host.Repeat }).At(Motion);
        Seq<Unicolour> hues = s_categorical.Map(colour => new Unicolour(theme.Palette.Gamut, ColourSpace.Oklch, colour.Oklch switch {
            { IsAchromatic: true } => (accent.Oklch.L, 0d, 0d),
            var hued => (accent.Oklch.L, accent.Oklch.C, hued.H),
        }).MapToRgbGamut()).Strict();
        Ordered = Arranged(hues.Take(1), hues.Skip(1));
    }

    public Theme Theme { get; }
    public HostAppearance Host { get; }
    public float Control { get; }
    public float Stem { get; }
    public bool Dark => Theme.Palette.Dark;
    public MotionLevel Motion { get; }
    public Timing Timing { get; }

    private (double Strong, double Soft, double Mark) Floors { get; }
    private Unicolour Ground { get; }
    private HashMap<Ink, Unicolour> Inks { get; }
    private Unicolour Accent { get; }
    private HashMap<StyleState, double> Fills { get; }
    private HashMap<TypeRole, SolvedType> Types { get; }
    private Seq<Unicolour> Ordered { get; }

    // --- [VALUES]

    public float this[Gap gap] => Theme.Metrics[gap];

    public float this[Length length]
        => length switch {
            Length.Gaps { Measure: var measure } => this[measure.Gap] * measure.Times,
            Length.Controls { Times: var times } => Control * times,
            Length.Icons { Times: var times } => Control * (float)Theme.Metrics.Icon * times,
            Length.Stems { Times: var times } => Stem * times,
            Length.Points { Value: var value } => value,
        };

    public SolvedType this[TypeRole role] => Types[role];

    public TierStyle this[Tier tier]
        => Theme.Tiers.Find(tier).IfNone(() => TierStyle.Standard[tier]) switch {
            var style when Host.Choices.Contains(DisplayChoice.LessTransparency) => style with { Backdrop = new Backdrop.Solid() },
            var style => style,
        };

    public Seq<Unicolour> Series(int count) => toSeq(Ordered.AsEnumerable().Repeat().Take(count)).Strict();

    // --- [PANES]

    public PaneColors Over(Tier tier, Option<(Unicolour Darkest, Unicolour Lightest)> beneath) {
        TierStyle style = this[tier];
        Unicolour ground = tier == Tier.Panel ? Host.Palette.Ground.ConvertToConfiguration(Theme.Palette.Gamut).MapToRgbGamut() : Ground;
        double opacity = (Panel: tier == Tier.Panel, style.Backdrop, beneath.IsSome, Clear: Kept(ground, 0d, beneath), Opaque: Kept(ground, 1d, beneath)) switch {
            (true, _, _, _, _) or (_, Backdrop.Solid, _, _, _) or (_, _, false, _, _) => 1d,
            (false, Backdrop.Blur or Backdrop.Glass, true, >= 0d, _) => (float)style.Least,
            (false, Backdrop.Blur or Backdrop.Glass, true, _, < 0d) => 1d,
            (false, Backdrop.Blur or Backdrop.Glass, true, _, _) => Brent.TryFindRoot(alpha => Kept(ground, alpha, beneath), 0d, 1d, PaneColors.Accuracy, PaneColors.Iterations, out double least)
                ? double.Max((float)style.Least, least)
                : 1d,
        };
        Seq<Unicolour> grounds = Composited(ground, opacity, beneath);
        return new PaneColors(
            ground,
            Fraction.Clamped((float)opacity),
            Inks.Map((ink, shade) => ink == Ink.Faint ? shade : PaneColors.Raised(shade, grounds, opacity switch {
                < 1d => Floors.Soft,
                _ => ink.Map(strong: Floors.Strong, soft: Floors.Soft, mark: Floors.Mark, faint: 1d),
            }, Theme.Palette.Gamut).Shade),
            PaneColors.Raised(Accent, grounds, Floors.Mark, Theme.Palette.Gamut).Shade,
            Fills,
            Theme.Palette.Gamut);
    }

    private double Kept(Unicolour ground, double opacity, Option<(Unicolour Darkest, Unicolour Lightest)> beneath)
        => Enumerable.Min(Composited(ground, opacity, beneath), under => Inks[Ink.Strong].Contrast(under)) - Floors.Soft;

    private Seq<Unicolour> Composited(Unicolour ground, double opacity, Option<(Unicolour Darkest, Unicolour Lightest)> beneath)
        => beneath.Match(
            Some: under => Seq(under.Darkest, under.Lightest).Map(region => new Unicolour(Theme.Palette.Gamut, ColourSpace.Rgb, ground.Rgb.Tuple, opacity).Blend(region, BlendMode.Normal)),
            None: () => Seq(ground));

    private static Seq<Unicolour> Arranged(Seq<Unicolour> chosen, Seq<Unicolour> left)
        => (from last in chosen.Last
            from next in toSeq(left.OrderByDescending(candidate => last.Difference(candidate, DeltaE.Ok)
                + Enum.GetValues<Cvd>().Sum(cvd => last.Simulate(cvd, 1d).Difference(candidate.Simulate(cvd, 1d), DeltaE.Ok)))).Head
            select Arranged(chosen.Add(next), left.Filter(held => !ReferenceEquals(held, next))))
            .IfNone(chosen);
}

public sealed record SolvedType(TextFace Face, float Size, Ink Ink, float Tracking, TextCase Case, bool Tabular) {
    internal Fin<float> Stem(Shaping shaping)
        => Face.Family.ToFin(Fault.Of(UIReason.Missing, Face)).Bind(family =>
            new SKFontStyle(Face.Weight.IfNone(SKFontStyleWeight.Normal), Face.Width.IfNone(SKFontStyleWidth.Normal), Face.Italic.Exists(identity) ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright)
                .Using(style => shaping.Matching(family, (SKFontStyleWeight)style.Weight, (SKFontStyleWidth)style.Width, style.Slant).Bind(Measured)
                    || Optional(SKFontManager.Default.MatchFamily(family, style)).Bind(typeface => typeface.Using(Measured)))
                .Filter(static width => width > 0f)
                .ToFin(Fault.Of(UIReason.Missing, family)));

    private Option<float> Measured(SKTypeface typeface)
        => new SKFont(typeface, Size).Using(static font => Optional(font.GetGlyphPath(font.GetGlyph('l'))).Map(static path => path.Using(static outline => outline.TightBounds.Width)));
}

public sealed record PaneColors {

    // --- [SEARCH]

    internal const double Accuracy = 1e-6;
    internal const int Iterations = 100;

    // --- [SOLVED]

    internal PaneColors(Unicolour ground, Fraction opacity, HashMap<Ink, Unicolour> inks, Unicolour accent, HashMap<StyleState, double> fills, Configuration gamut)
        => (Ground, Opacity, Inks, Accent, Fills, Gamut) = (ground, opacity, inks, accent, fills, gamut);

    public Unicolour Ground { get; }
    public Fraction Opacity { get; }

    private HashMap<Ink, Unicolour> Inks { get; }
    private Unicolour Accent { get; }
    private HashMap<StyleState, double> Fills { get; }
    private Configuration Gamut { get; }

    // --- [COLORS]

    public Unicolour this[Ink ink] => Inks[ink];

    public Unicolour this[Hue hue] => new Unicolour(Gamut, ColourSpace.Oklch, Accent.Oklch.L, Accent.Oklch.C, hue.Degrees).MapToRgbGamut();

    public Unicolour Fill(StyleState tone) => new(Gamut, ColourSpace.Rgb, Inks[Ink.Strong].Rgb.Tuple, Fills.Find(tone).IfNone(() => Fills[StyleState.Rest]));

    public Unicolour On(Unicolour fill)
        => (Inks[Ink.Strong].Contrast(fill) - Ground.Contrast(fill)) switch {
            >= 0d => Inks[Ink.Strong],
            _ => Ground,
        };

    internal static (Unicolour Shade, double Reached) Raised(Unicolour color, Seq<Unicolour> grounds, double ratio, Configuration gamut) {
        Unicolour held = color.ConvertToConfiguration(gamut).MapToRgbGamut();
        Func<Unicolour, double> reached = shade => Enumerable.Min(grounds, ground => shade.Contrast(ground));
        Func<double, Unicolour> lit = lightness => new Unicolour(gamut, ColourSpace.Oklch, lightness, held.Oklch.C, held.Oklch.H, held.Alpha.A).MapToRgbGamut();
        Seq<(double From, double To)> spans = (held.Oklch.L - Enumerable.Average(grounds, static ground => ground.Oklch.L)) switch {
            >= 0d => [(held.Oklch.L, 1d), (held.Oklch.L, 0d)],
            _ => [(held.Oklch.L, 0d), (held.Oklch.L, 1d)],
        };
        Unicolour shade = (reached(held) - ratio) switch {
            >= 0d => held,
            _ => spans.Find(span => reached(lit(span.To)) - ratio - Accuracy >= 0d)
                .Bind(span => Brent.TryFindRoot(lightness => reached(lit(lightness)) - ratio - Accuracy, span.From, span.To, Accuracy, Iterations, out double root) ? Some(lit(root)) : None)
                .IfNone(() => spans.Map(span => lit(span.To)).OrderByDescending(reached).First()),
        };
        return (shade, reached(shade));
    }
}
