using MathNet.Numerics.RootFinding;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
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
            scale with { Stated = [(TypeRole.Code, scale.Styled(TypeRole.Code) with { Face = host.CodeFace })] },
            new Rounding(host.CornerShare));
    }

    public static Theme Neutral(Theme host)
        => host with {
            Palette = (host.Palette.Dark switch {
                true => host.Palette with { Ground = new Unicolour("#2D2D2D"), Ink = Css.Gainsboro },
                false => host.Palette with { Ground = new Unicolour("#EBEBEB"), Ink = new Unicolour("#282828") },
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
        HashMap<TypeRole, SolvedType> types = toHashMap(toSeq(TypeRole.Items).Map(role => (role, TypeScale.Solved(TypeScale.Styled(role)))));
        return (
            Fault.Unless(Tiers.Values.All(static tier => (float)tier.Least <= (float)tier.Most && tier.LightThreshold is >= 0d and <= 1d
                    && tier.AccentFloor.ForAll(static ratio => ratio is >= 1d and <= 21d) && tier.MarkFloor.ForAll(static ratio => ratio is >= 1d and <= 21d))
                && Wash.Height is >= 0f and < float.PositiveInfinity && Wash.Strength is >= 0f and <= 1f, UIReason.Range, (Tiers, Wash)),
            Fault.Unless(tokens is ( > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity, > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity, >= 0f and < float.PositiveInfinity, >= 0f),
                UIReason.Range, tokens),
            Seq((Level: Ink.Strong, Floor: floors.Strong), (Level: Ink.Soft, Floor: floors.Soft), (Level: Ink.Mark, Floor: floors.Mark))
                .Traverse(held => Floored(held.Level, ink, ground, held.Floor).Map(shade => (held.Level, shade))).As(),
            Reaching(PaletteHue.Accent, Palette.Accent, ground, floors.Mark),
            types[TypeRole.Label].Stem(host.Shaping))
            .Apply(static (_, _, inks, accent, stem) => (Inks: toHashMap(inks), Accent: accent, Stem: stem))
            .As()
            .Bind(held => StyleSheet.Washed(Wash).Map(wash => new SolvedTheme(
                this,
                host,
                floors,
                ground,
                held.Inks.Add(Ink.Faint, new Unicolour(Palette.Gamut, ColourSpace.Rgb, ink.Rgb.Tuple, (float)Palette.Faint)),
                held.Accent,
                (Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Resting), Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Hover), Filled(held.Inks[Ink.Strong], ground, Palette.Fills.Press)),
                types,
                held.Stem,
                wash)));
    }

    private Fin<Unicolour> Floored(Ink level, Unicolour ink, Unicolour ground, double floor)
        => Reaching(level, ink, ground, floor).Map(shade => PaneColors.Passing(share => Mixed(shade, ground, share).Contrast(ground) - floor, 1d, 0d).Map(share => Mixed(shade, ground, share)).IfNone(shade));

    private Fin<Unicolour> Reaching<TRole>(TRole role, Unicolour color, Unicolour ground, double floor)
        => PaneColors.Raised(color, (ground.RelativeLuminance, ground.RelativeLuminance), floor, Palette.Gamut) switch {
            (var shade, var reached) when reached >= floor => shade,
            (_, var reached) => Fault.Of(UIReason.Range, (role, ground.Hex, reached)),
        };

    private static Unicolour Mixed(Unicolour shade, Unicolour ground, double amount) => shade.Mix(ground, ColourSpace.Oklab, amount, premultiplyAlpha: false).MapToRgbGamut();

    private double Filled(Unicolour strong, Unicolour ground, int steps)
        => Brent.TryFindRoot(alpha => new Unicolour(Palette.Gamut, ColourSpace.Rgb, strong.Rgb.Tuple, alpha).Blend(ground, BlendMode.Normal).Difference(ground, DeltaE.Ok) - steps * Palette.Distinction, 0d, 1d, PaneColors.Accuracy, PaneColors.Iterations, out double opacity)
            ? opacity
            : 1d;
}

public sealed record Elevation(float Drop, float Spread, float Strength);

public sealed record Wash(float Height, float Strength = 1f) {
    public Seq<Unicolour> Bands { get; init; } = [];
    public static Wash None { get; } = new(0f, 0f);
}

public sealed record Palette(Unicolour Ground, Unicolour Ink, Unicolour Accent) {
    public Option<Hue> Changed { get; init; }
    public Hue Good { get; init; } = new(150d);
    public Hue Warning { get; init; } = new(64d);
    public Hue Failed { get; init; } = new(29d);
    public (double Strong, double Soft, double Mark) Contrast { get; init; } = (7d, 4.5d, 3d);
    public (double Strong, double Soft, double Mark) MoreContrast { get; init; } = (10d, 7d, 4.5d);
    public double Distinction { get; init; } = 0.02d;
    public (int Resting, int Hover, int Press) Fills { get; init; } = (2, 4, 6);
    public Fraction Faint { get; init; } = new(0.38f);
    public Configuration Gamut { get; init; } = Configuration.Default;

    public bool Dark => Ground.Oklch.L < Ink.Oklch.L;
}

public readonly record struct Hue(double Degrees);

[SmartEnum]
public sealed partial class PaletteHue {
    public static readonly PaletteHue Accent = new();
    public static readonly PaletteHue Mark = new();
    public static readonly PaletteHue Changed = new();
    public static readonly PaletteHue Good = new();
    public static readonly PaletteHue Warning = new();
    public static readonly PaletteHue Failed = new();
}

[SmartEnum]
public sealed partial class Ink {
    public static readonly Ink Strong = new();
    public static readonly Ink Soft = new();
    public static readonly Ink Mark = new();
    public static readonly Ink Faint = new();
}

public sealed record Metrics(float Control, double Ratio = 1.5d) {
    public double First { get; init; } = 1d / 6d;
    public double Icon { get; init; } = 2d / 3d;
    public double Label { get; init; } = 0.4d;
    public double Compact { get; init; } = 0.8d;
    public HashMap<Gap, float> Stated { get; init; }

    public float Points(Gap gap) => Stated.Find(gap).IfNone(() => float.Round((float)(Control * First * double.Pow(Ratio, gap.Step)), MidpointRounding.ToEven));
}

[SmartEnum]
public sealed partial class Gap {
    public static readonly Gap Row = new(0);
    public static readonly Gap Cell = new(1);
    public static readonly Gap Inner = new(2);
    public static readonly Gap Float = new(3);
    public static readonly Gap Inset = new(4);
    public static readonly Gap Group = new(4);
    public static readonly Gap Margin = new(5);

    public int Step { get; }
}

public closed record Metric {
    public sealed record Gaps(Measure Measure) : Metric;

    public sealed record Controls(float Times) : Metric;

    public sealed record Icons(float Times) : Metric;

    public sealed record Stems(float Times) : Metric;

    public sealed record Points(float Value) : Metric;

    public static implicit operator Metric(Gap gap) => new Gaps(gap);

    public static implicit operator Metric(Measure measure) => new Gaps(measure);
}

public sealed record Rounding(float Share) {
    public static Rounding Standard { get; } = new(0.25f);

    public float Most { get; init; } = float.PositiveInfinity;
    public CornerCurve Curve { get; init; } = CornerCurve.Continuous;
}

[SmartEnum]
public sealed partial class CornerCurve {
    public static readonly CornerCurve Circular = new(static shape => Outline.Built(path => path.AddRoundRect(shape, SKPathDirection.Clockwise)));
    public static readonly CornerCurve Continuous = new(Outline.Continuous);

    [UseDelegateFromConstructor]
    public partial SKPath Traced(SKRoundRect shape);
}

public sealed record TypeScale(TextFace Face, float Size, double Ratio = 1.125d) {
    public HashMap<TypeRole, TypeStyle> Stated { get; init; }

    public TypeStyle Styled(TypeRole role)
        => Stated.Find(role).IfNone(() => role.Switch(
            title: static () => new TypeStyle(0, (int)SKFontStyleWeight.SemiBold, Ink.Strong),
            heading: static () => new TypeStyle(1, (int)SKFontStyleWeight.SemiBold, Ink.Strong),
            label: static () => new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Soft),
            prose: static () => new TypeStyle(1, (int)SKFontStyleWeight.Normal, Ink.Strong),
            body: static () => new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Strong),
            value: static () => new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Strong) { Tabular = true },
            note: static () => new TypeStyle(-1, (int)SKFontStyleWeight.Normal, Ink.Soft) { Tabular = true },
            reading: static () => new TypeStyle(1, (int)SKFontStyleWeight.SemiBold, Ink.Strong) { Tabular = true },
            figure: static () => new TypeStyle(5, (int)SKFontStyleWeight.Normal, Ink.Strong) { Tabular = true },
            code: static () => new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Strong) { Face = TextFace.Tabular }));

    internal SolvedType Solved(TypeStyle style)
        => new(
            Face.Combine(new TextFace { Weight = (SKFontStyleWeight)style.Weight }).Combine(style.Face),
            (float)(double.Round(Size * double.Pow(Ratio, style.Step) * 2d, MidpointRounding.ToEven) / 2d),
            style.Ink,
            style.Tracking,
            style.Case,
            style.Tabular);
}

public sealed record TypeStyle(int Step, int Weight, Ink Ink) {
    public float Tracking { get; init; }
    public TextCase Case { get; init; } = TextCase.Written;
    public bool Tabular { get; init; }
    public TextFace Face { get; init; } = TextFace.Empty;
}

[SmartEnum]
public sealed partial class TypeRole {
    public static readonly TypeRole Title = new();
    public static readonly TypeRole Heading = new();
    public static readonly TypeRole Label = new();
    public static readonly TypeRole Prose = new();
    public static readonly TypeRole Body = new();
    public static readonly TypeRole Value = new();
    public static readonly TypeRole Note = new();
    public static readonly TypeRole Reading = new();
    public static readonly TypeRole Figure = new();
    public static readonly TypeRole Code = new();
}

[SmartEnum]
public sealed partial class TextCase {
    public static readonly TextCase Written = new();
    public static readonly TextCase Upper = new();
    public static readonly TextCase Lower = new();
}

[SmartEnum]
public sealed partial class Tier {
    public static readonly Tier Panel = new(StyleRole.Panel);
    public static readonly Tier Card = new(StyleRole.Card);
    public static readonly Tier Strip = new(StyleRole.Strip);
    public static readonly Tier Tag = new(StyleRole.Tag);
    public static readonly Tier Menu = new(StyleRole.Menu);
    public static readonly Tier Modal = new(StyleRole.Dialog);
    public static readonly Tier Body = new(StyleRole.Body);

    public StyleRole Role { get; }
}

public sealed record TierStyle(Backdrop Backdrop, Gap Inset) {
    private static readonly Backdrop.Blur s_frost = new(Gap.Margin) { Saturation = 1.8d };

    public static HashMap<Tier, TierStyle> Standard { get; } = [
        (Tier.Panel, new TierStyle(new Backdrop.Solid(), Gap.Inset)),
        (Tier.Card, new TierStyle(s_frost, Gap.Inset) { Elevation = 1f }),
        (Tier.Strip, new TierStyle(s_frost, Gap.Row) { Elevation = 1f }),
        (Tier.Tag, new TierStyle(s_frost with { Radius = Gap.Float }, Gap.Inner) { Elevation = 0.5f }),
        (Tier.Menu, new TierStyle(s_frost, Gap.Row) { Elevation = 1f }),
        (Tier.Modal, new TierStyle(s_frost, Gap.Inset) { Elevation = 1.5f }),
        (Tier.Body, new TierStyle(new Backdrop.Solid(), Gap.Cell)),
    ];

    public float Elevation { get; init; }
    public Fraction Least { get; init; }
    public Fraction Most { get; init; } = Fraction.MaxValue;
    public Option<double> AccentFloor { get; init; }
    public Option<Unicolour> Surface { get; init; }
    public Option<Unicolour> LightSurface { get; init; }
    public Option<Fraction> LightOpacity { get; init; }
    public double LightThreshold { get; init; } = 0.55d;
    public Option<double> MarkFloor { get; init; }
    public Option<Unicolour> MarkSurface { get; init; }
}

public closed record Backdrop {
    public sealed record Solid : Backdrop;

    public sealed record Blur(Measure Radius) : Backdrop {
        public double Saturation { get; init; } = 1d;
        public Seq<Filter> Filters { get; init; }
    }

    public sealed record Glass(GlassStyle Style) : Backdrop {
        public Measure Spacing { get; init; } = Gap.Float;
        public Option<float> Refraction { get; init; }
        public Seq<Filter> Filters { get; init; }
    }
}

[SmartEnum]
public sealed partial class GlassStyle {
    public static readonly GlassStyle Regular = new();
    public static readonly GlassStyle Clear = new();
}
