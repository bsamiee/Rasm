using MathNet.Numerics.RootFinding;
using Rasm.UI.Hosting;
using Rasm.UI.Motion;
using Rasm.UI.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Theme(Palette Palette, Metrics Metrics, TypeScale TypeScale, Rounding Rounding) {

    // --- [SCHEMES]

    public static Theme Of(HostAppearance host) {
        TypeScale scale = new(host.Face, host.TextSize);
        return new(
            host.Palette,
            new Metrics(host.ControlHeight),
            scale with { Stated = [(TypeRole.Code, scale[TypeRole.Code] with { Face = host.CodeFace })] },
            new Rounding(host.ControlHeight switch {
                > 0f => host.ControlCorner / host.ControlHeight,
                _ => 0f,
            }));
    }

    public static Theme Neutral(Theme host)
        => host with {
            Palette = ((host.Palette.Ground.Oklch.L - host.Palette.Ink.Oklch.L) switch {
                < 0d => host.Palette with { Ground = new Unicolour("#2D2D2D"), Ink = Css.Gainsboro },
                _ => host.Palette with { Ground = new Unicolour("#EBEBEB"), Ink = new Unicolour("#282828") },
            }) with { Accent = Css.RoyalBlue },
            Metrics = host.Metrics with { Control = 20f },
            Rounding = host.Rounding with { Share = 0.2f },
            TypeScale = host.TypeScale with { Face = host.TypeScale.Face.Combine(new TextFace { Weight = SKFontStyleWeight.Light }) },
            Rules = host.Rules.Combine(StyleSheet.Hueless),
        };

    public static Theme Glass(Theme host)
        => host with {
            Tiers = TierStyle.Standard.Union(host.Tiers, static (_, _, stated) => stated)
                .Map(static (tier, style) => tier == Tier.Panel || tier == Tier.Body ? style : style with { Backdrop = new Backdrop.Glass(GlassStyle.Regular) }),
        };

    // --- [TOKENS]

    public Elevation Elevation { get; init; } = new(Drop: 0.1f, Spread: 0.35f, Strength: 0.24f);
    public Wash Wash { get; init; } = Wash.None;
    public Timing Timing { get; init; } = new();
    public MotionLevel Motion { get; init; } = MotionLevel.Full;
    public HashMap<Tier, TierStyle> Tiers { get; init; } = TierStyle.Standard;
    public StyleSheet Rules { get; init; } = StyleSheet.Empty;

    // --- [SOLVING]

    public Fin<SolvedTheme> Solved(HostAppearance host) {
        (double Strong, double Soft, double Mark) floors = host.Choices.Contains(DisplayChoice.MoreContrast) ? Palette.MoreContrast : Palette.Contrast;
        (float Size, double Scale, float Control, double Steps, float Share, float Most) tokens = (TypeScale.Size, TypeScale.Ratio, Metrics.Control, Metrics.Ratio, Rounding.Share, Rounding.Most);
        Unicolour ground = Palette.Ground.ConvertToConfiguration(Palette.Gamut).MapToRgbGamut();
        Unicolour ink = Palette.Ink.ConvertToConfiguration(Palette.Gamut).MapToRgbGamut();
        HashMap<TypeRole, SolvedType> types = toHashMap(toSeq(TypeRole.Items).Map(role => (role, TypeScale.Solved(TypeScale[role]))));
        return (
            Fault.Unless(tokens is ( > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity, > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity, >= 0f and < float.PositiveInfinity, >= 0f),
                UIReason.Range, tokens),
            Seq((Level: Ink.Strong, Floor: floors.Strong), (Level: Ink.Soft, Floor: floors.Soft), (Level: Ink.Mark, Floor: floors.Mark))
                .Traverse(held => Floored(held.Level, ink, ground, held.Floor).Map(shade => (held.Level, shade))).As(),
            Reaching(PaletteHue.Accent, Palette.Accent, ground, floors.Mark),
            Stem(types[TypeRole.Label]))
            .Apply(static (_, inks, accent, stem) => (Inks: toHashMap(inks), Accent: accent, Stem: stem))
            .As()
            .Map(held => new SolvedTheme(
                this,
                host,
                floors,
                ground,
                held.Inks.Add(Ink.Faint, new Unicolour(Palette.Gamut, ColourSpace.Rgb, ink.Rgb.Tuple, (float)Palette.Faint)),
                held.Accent,
                (Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Rest), Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Hover), Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Press)),
                types,
                held.Stem));
    }

    private Fin<Unicolour> Floored(Ink level, Unicolour ink, Unicolour ground, double floor)
        => Reaching(level, ink, ground, floor).Map(shade => Brent.TryFindRoot(share => Mixed(shade, ground, share).Contrast(ground) - floor - PaneColors.Accuracy, 0d, 1d, PaneColors.Accuracy, PaneColors.Iterations, out double amount)
            ? Mixed(shade, ground, amount)
            : shade);

    private Fin<Unicolour> Reaching<TRole>(TRole role, Unicolour color, Unicolour ground, double floor)
        => PaneColors.Raised(color, [ground], floor, Palette.Gamut) switch {
            (var shade, var reached) when reached >= floor => shade,
            (_, var reached) => Fault.Of(UIReason.Range, (role, ground.Hex, reached)),
        };

    private static Unicolour Mixed(Unicolour shade, Unicolour ground, double amount) => shade.Mix(ground, ColourSpace.Oklab, amount, premultiplyAlpha: false).MapToRgbGamut();

    private double Filled(Unicolour strong, Unicolour ground, int steps)
        => Brent.TryFindRoot(alpha => new Unicolour(Palette.Gamut, ColourSpace.Rgb, strong.Rgb.Tuple, alpha).Blend(ground, BlendMode.Normal).Difference(ground, DeltaE.Ok) - steps * Palette.Distinction, 0d, 1d, PaneColors.Accuracy, PaneColors.Iterations, out double opacity)
            ? opacity
            : 1d;

    private static Fin<float> Stem(SolvedType label)
        => label.Face.Family.ToFin(Fault.Of(UIReason.Missing, label.Face)).Bind(family =>
            new SKFontStyle(label.Face.Weight.IfNone(SKFontStyleWeight.Normal), label.Face.Width.IfNone(SKFontStyleWidth.Normal), label.Face.Italic.Exists(identity) ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright)
                .Using(style => Optional(SKFontManager.Default.MatchFamily(family, style)))
                .Bind(typeface => typeface.Using(held => new SKFont(held, label.Size).Using(static font => Optional(font.GetGlyphPath(font.GetGlyph('l'))).Map(static path => path.Using(static outline => outline.TightBounds.Width)))))
                .Filter(static width => width > 0f)
                .ToFin(Fault.Of(UIReason.Missing, family)));
}

public sealed record Elevation(float Drop, float Spread, float Strength);

public sealed record Wash(float Height, float Strength) {
    public static Wash None { get; } = new(0f, 0f);
}
