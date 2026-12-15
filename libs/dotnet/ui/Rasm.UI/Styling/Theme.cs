using MathNet.Numerics.RootFinding;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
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

    private const float NeutralControl = 20f;
    private const float NeutralCorner = 4f;

    private static readonly Palette s_neutralLight = new(new Unicolour("#EBEBEB"), new Unicolour("#282828"), Css.RoyalBlue);
    private static readonly Palette s_neutralDark = s_neutralLight with { Ground = new Unicolour("#2D2D2D"), Ink = Css.Gainsboro };
    private static readonly TextFace s_neutralFace = new() { Weight = SKFontStyleWeight.Light };

    public static Theme Of(HostAppearance host) {
        TypeScale scale = new(host.Face, host.TextSize);
        return new(
            host.Palette,
            new Metrics(host.ControlHeight),
            scale with { Stated = scale.Stated.AddOrUpdate(TypeRole.Code, scale[TypeRole.Code] with { Face = host.CodeFace }) },
            new Rounding(host.ControlHeight switch {
                > 0f => host.ControlCorner / host.ControlHeight,
                _ => 0f,
            }));
    }

    public static Theme Neutral(Theme host) {
        Palette scheme = (host.Palette.Ground.Oklch.L - host.Palette.Ink.Oklch.L) switch {
            < 0d => s_neutralDark,
            _ => s_neutralLight,
        };
        return host with {
            Palette = host.Palette with { Ground = scheme.Ground, Ink = scheme.Ink, Accent = scheme.Accent },
            Metrics = host.Metrics with { Control = NeutralControl },
            Rounding = host.Rounding with { Share = NeutralCorner / NeutralControl },
            TypeScale = host.TypeScale with { Face = host.TypeScale.Face.Combine(s_neutralFace) },
            Rules = host.Rules.Combine(StyleSheet.Hueless),
        };
    }

    public static Theme Glass(Theme host)
        => host with {
            Tiers = toHashMap(toSeq(Tier.Items).Map(tier => (Held: tier, Style: host.Tiers.Find(tier).IfNone(() => TierStyle.Standard[tier]))).Map(static held => (held.Held, held.Held == Tier.Panel || held.Held == Tier.Body
                ? held.Style
                : held.Style with { Backdrop = new Backdrop.Glass(GlassStyle.Regular) }))),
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
        Configuration gamut = Palette.Gamut;
        Unicolour ground = Palette.Ground.ConvertToConfiguration(gamut).MapToRgbGamut();
        Unicolour ink = Palette.Ink.ConvertToConfiguration(gamut).MapToRgbGamut();
        HashMap<TypeRole, SolvedType> types = toHashMap(toSeq(TypeRole.Items).Map(role => (Role: role, Style: TypeScale[role])).Map(held => (held.Role, new SolvedType(
            TypeScale.Face.Combine(new TextFace { Weight = (SKFontStyleWeight)held.Style.Weight }).Combine(held.Style.Face),
            float.Round((float)(TypeScale.Size * double.Pow(TypeScale.Ratio, held.Style.Step)) * 2f) / 2f,
            held.Style.Ink,
            held.Style.Tracking,
            held.Style.Case,
            held.Style.Tabular))));
        return (
            Fault.Unless(float.IsFinite(TypeScale.Size) && TypeScale.Size > 0f && float.IsFinite(Metrics.Control) && Metrics.Control > 0f && float.IsFinite(Rounding.Share) && Rounding.Share >= 0f,
                UIReason.Range, (TypeScale.Size, Metrics.Control, Rounding.Share)),
            Seq((Level: Ink.Strong, Floor: floors.Strong), (Level: Ink.Soft, Floor: floors.Soft), (Level: Ink.Mark, Floor: floors.Mark))
                .Traverse(held => Floored(held.Level, ink, ground, held.Floor, gamut).Map(shade => (held.Level, shade))).As(),
            Reaching(PaletteHue.Accent, Palette.Accent, ground, floors.Mark, gamut),
            Stem(types[TypeRole.Label]))
            .Apply(static (_, inks, accent, stem) => (Inks: toHashMap(inks), Accent: accent, Stem: stem))
            .As()
            .Map(held => new SolvedTheme(
                this,
                host,
                floors,
                ground,
                held.Inks.Add(Ink.Faint, new Unicolour(gamut, ColourSpace.Rgb, ink.Rgb.Tuple, (float)Palette.Faint)),
                held.Accent,
                (Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Rest * Palette.Distinction, gamut),
                    Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Hover * Palette.Distinction, gamut),
                    Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Press * Palette.Distinction, gamut)),
                types,
                held.Stem));
    }

    private static Fin<Unicolour> Floored(Ink level, Unicolour ink, Unicolour ground, double floor, Configuration gamut)
        => (ink.Contrast(ground) - floor) switch {
            >= 0d => Brent.TryFindRoot(share => Mixed(ink, ground, share, gamut).Contrast(ground) - floor - PaneColors.Accuracy, 0d, 1d, PaneColors.Accuracy, PaneColors.Iterations, out double amount)
                ? Mixed(ink, ground, amount, gamut)
                : ink,
            _ => Reaching(level, ink, ground, floor, gamut),
        };

    private static Fin<Unicolour> Reaching<TRole>(TRole role, Unicolour color, Unicolour ground, double floor, Configuration gamut)
        => PaneColors.Raised(color, [ground], floor, gamut) switch {
            (var shade, var reached) when reached >= floor => shade,
            (_, var reached) => Fault.Of(UIReason.Range, (role, ground.Hex, reached)),
        };

    private static Unicolour Mixed(Unicolour ink, Unicolour ground, double amount, Configuration gamut)
        => ink.Mix(ground, ColourSpace.Oklab, amount, premultiplyAlpha: false).ConvertToConfiguration(gamut).MapToRgbGamut();

    private static double Filled(Unicolour strong, Unicolour ground, double distinction, Configuration gamut)
        => (Distinct(strong, ground, 1d, gamut) - distinction) switch {
            < 0d => 1d,
            _ => Brent.TryFindRoot(alpha => Distinct(strong, ground, alpha, gamut) - distinction, 0d, 1d, PaneColors.Accuracy, PaneColors.Iterations, out double opacity) ? opacity : 1d,
        };

    private static double Distinct(Unicolour ink, Unicolour ground, double opacity, Configuration gamut)
        => new Unicolour(gamut, ColourSpace.Rgb, ink.Rgb.Tuple, opacity).Over(ground).Difference(ground, DeltaE.Ok);

    private static Fin<float> Stem(SolvedType label)
        => from family in label.Face.Family.ToFin(Fault.Of(UIReason.Missing, label.Face))
           from width in new SKFontStyle(label.Face.Weight.IfNone(SKFontStyleWeight.Normal), label.Face.Width.IfNone(SKFontStyleWidth.Normal), label.Face.Italic.Exists(identity) ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright)
               .Using(style => Optional(SKFontManager.Default.MatchFamily(family, style)))
               .Bind(typeface => typeface.Using(held => new SKFont(held, label.Size).Using(font => Optional(font.GetGlyphPath(held.GetGlyph('l'))).Map(static path => path.Using(static outline => outline.TightBounds.Width)))))
               .Filter(static width => width > 0f)
               .ToFin(Fault.Of(UIReason.Missing, family))
           select width;
}

public sealed record Elevation(float Drop, float Spread, float Strength);

public sealed record Wash(float Height, float Strength) {
    public static Wash None { get; } = new(0f, 0f);
}
