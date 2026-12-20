using System.Numerics;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Typography;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Theme(Palette Palette, Metrics Metrics, TypeScale TypeScale, Rounding Rounding) {

    // --- [SCHEMES]

    public static Theme Of(HostAppearance host)
        => new(
            host.Palette,
            new Metrics(host.ControlHeight),
            new TypeScale(host.Face, host.TextSize).Styled(TypeRole.Code, style => style with { Face = host.CodeFace }),
            new Rounding(host.CornerShare));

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
    public Timing Timing { get; init; } = new();
    public MotionLevel Motion { get; init; } = MotionLevel.Full;
    public IconFamily Icons { get; init; } = IconFamily.Lucide;
    public HashMap<Tier, TierStyle> Tiers { get; init; } = TierStyle.Standard;
    public StyleSheet Rules { get; init; } = StyleSheet.Empty;

    // --- [SOLVING]

    public Fin<SolvedTheme> Solved(HostAppearance host) {
        (double Strong, double Soft, double Mark) floors = host.Choices.Contains(DisplayChoice.MoreContrast) ? Palette.MoreContrast : Palette.Contrast;
        (float Size, double Scale, float Control, double Steps, float Share) tokens = (TypeScale.Size, TypeScale.Ratio, Metrics.Control, Metrics.Ratio, Rounding.Share);
        HashMap<TypeRole, SolvedType> types = toHashMap(toSeq(TypeRole.Items).Map(role => (role, TypeScale.Solved(TypeScale.Styled(role)))));
        return (
            Fault.Unless(Tiers.Values.All(static tier => (float)tier.Least <= (float)tier.Most && tier.LightThreshold is >= 0d and <= 1d
                    && tier.AccentFloor.ForAll(static ratio => ratio is >= 1d and <= 21d)
                    && tier.MarkFloor.ForAll(static ratio => ratio is >= 1d and <= 21d)), SkiaReason.Range, Tiers),
            Fault.Unless(floors is ( >= 1d and <= 21d, >= 1d and <= 21d, >= 1d and <= 21d), SkiaReason.Range, floors),
            Fault.Unless(tokens is ( > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity,
                > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity, >= 0f and < float.PositiveInfinity),
                SkiaReason.Range, tokens),
            Fault.Unless(types.Values.All(static style => style.Size is > 0f and < float.PositiveInfinity && float.IsFinite(style.Tracking)
                && style.Face.LetterSpacing.ForAll(float.IsFinite) && style.Face.LineHeight.ForAll(static height => height is > 0f and < float.PositiveInfinity)),
                SkiaReason.Range, TypeScale),
            Fault.Unless((Metrics.First, Metrics.Icon, Metrics.Label, Metrics.Compact) is ( >= 0d and < double.PositiveInfinity, >= 0d and < double.PositiveInfinity,
                    >= 0d and < double.PositiveInfinity, >= 0d and < double.PositiveInfinity)
                && Metrics.Stated.Values.All(static points => points is >= 0f and < float.PositiveInfinity), SkiaReason.Range, Metrics))
            .Apply(static (_, _, _, _, _) => unit).As().Bind(_ =>
                types[TypeRole.Label].Stem(host.Shaping).Map(stem => new SolvedTheme(this, host, floors, types, stem)));
    }

    internal HashMap<Ink, Unicolour> InksOver(Unicolour ink, Unicolour ground, (double Strong, double Soft, double Mark) floors) {
        double luminance = ground.RelativeLuminance;
        Unicolour pigment = ink.ConvertToConfiguration(Palette.Gamut).MapToRgbGamut().WithAlpha(1d);
        return [(Ink.Strong, Floored(floors.Strong)), (Ink.Soft, Floored(floors.Soft)), (Ink.Mark, Floored(floors.Mark)),
            (Ink.Faint, pigment.WithAlpha((float)Palette.Faint))];

        Unicolour Floored(double floor) => PaneColors.Raised(pigment, (luminance, luminance), floor, Palette.Gamut) switch {
            (var shade, var reached) when reached > floor => PaneColors.Passing(share => Mixed(shade, ground, share).Contrast(ground) - floor, 1d, 0d)
                .Map(share => Mixed(shade, ground, share)).IfNone(shade),
            (var shade, _) => shade,
        };
    }

    private static Unicolour Mixed(Unicolour shade, Unicolour ground, double amount) => shade.Mix(ground, ColourSpace.Oklab, amount, premultiplyAlpha: false).MapToRgbGamut();

    internal HashMap<StyleState, double> FillsOver(Unicolour ink, Unicolour ground) {
        double pressed = Filled(Palette.Fills.Press);
        return [(StyleState.Rest, Filled(Palette.Fills.Resting)), (StyleState.Hovered, Filled(Palette.Fills.Hover)),
            (StyleState.Pressed, pressed), (StyleState.Dragged, pressed), (StyleState.Disabled, 0d)];

        double Filled(int steps)
            => steps <= 0 || Palette.Distinction <= 0d
                ? 0d
                : PaneColors.Passing(alpha => ink.WithAlpha(alpha).Blend(ground, BlendMode.Normal).Difference(ground, DeltaE.Ok) - steps * Palette.Distinction, 0d, 1d)
                    .IfNone(1d);
    }
}

public sealed record Elevation(float Drop, float Spread, float Strength);

public sealed record Palette(Unicolour Ground, Unicolour Ink, Unicolour Accent) {
    public Option<Angle> Changed { get; init; }
    public Angle Good { get; init; } = Angle.FromDegrees(150d);
    public Angle Warning { get; init; } = Angle.FromDegrees(64d);
    public Angle Failed { get; init; } = Angle.FromDegrees(29d);
    public (double Strong, double Soft, double Mark) Contrast { get; init; } = (7d, 4.5d, 3d);
    public (double Strong, double Soft, double Mark) MoreContrast { get; init; } = (10d, 7d, 4.5d);
    public double Distinction { get; init; } = 0.02d;
    public (int Resting, int Hover, int Press) Fills { get; init; } = (2, 4, 6);
    public Fraction Faint { get; init; } = new(0.38f);
    public Configuration Gamut { get; init; } = Configuration.Default;

    public bool Dark => Ground.Oklch.L < Ink.Oklch.L;
}

[SmartEnum]
public sealed partial class PaletteHue {
    public static readonly PaletteHue Accent = new(static (colors, palette, tint)
        => tint.Equals(Angle.FromDegrees(palette.Accent.Oklch.H)) ? colors.Accent : colors.Hued(tint));
    public static readonly PaletteHue Mark = new(static (colors, _, _) => colors.Mark);
    public static readonly PaletteHue Changed = new(static (colors, palette, tint) => colors.Hued(palette.Changed.IfNone(tint)));
    public static readonly PaletteHue Good = new(static (colors, palette, _) => colors.Hued(palette.Good));
    public static readonly PaletteHue Warning = new(static (colors, palette, _) => colors.Hued(palette.Warning));
    public static readonly PaletteHue Failed = new(static (colors, palette, _) => colors.Hued(palette.Failed));

    [UseDelegateFromConstructor]
    internal partial Unicolour Resolved(PaneColors colors, Palette palette, Angle tint);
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
    public sealed record Gaps(Gap Gap, float Times = 1f) : Metric {
        public float Times { get; } = Ranged(Times).ThrowIfFail();
    }

    public sealed record Controls(float Times) : Metric {
        public float Times { get; } = Ranged(Times).ThrowIfFail();
    }

    public sealed record Icons(float Times) : Metric {
        public float Times { get; } = Ranged(Times).ThrowIfFail();
    }

    public sealed record Stems(float Times) : Metric {
        public float Times { get; } = Ranged(Times).ThrowIfFail();
    }

    public sealed record Points(float Value) : Metric {
        public float Value { get; } = Ranged(Value).ThrowIfFail();

        [MethodShape]
        public static Fin<Points> Validated(float value) => Ranged(value).Map(static length => new Points(length));
    }

    public static implicit operator Metric(Gap gap) => new Gaps(gap);

    private static Fin<float> Ranged(float length) => Fault.Unless(length is >= 0f and < float.PositiveInfinity, SkiaReason.Range, length).Map(_ => length);
}

public sealed record Rounding(float Share) {
    public static Rounding Standard { get; } = new(0.25f);

    public Option<Metric> Most { get; init; }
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

    public TypeStyle Styled(TypeRole role) => Stated.Find(role).IfNone(role.Default);

    public TypeScale Styled(TypeRole role, Func<TypeStyle, TypeStyle> change)
        => this with { Stated = Stated.AddOrUpdate(role, change(Styled(role))) };

    internal SolvedType Solved(TypeStyle style) {
        float size = style.Face.Size.IfNone(() => (float)(Face.Size.IfNone(Size) * double.Pow(Ratio, style.Step)));
        TextFace face = (style.Tabular ? TextFace.Tabular : TextFace.Empty)
            .Combine(Face)
            .Combine(new TextFace { Weight = style.Weight.Map(static weight => (SKFontStyleWeight)weight) })
            .Combine(style.Face);
        return new(face with { Size = size }, size, style.Ink, style.Tracking, style.Case, style.Tabular);
    }
}

public sealed record TypeStyle(int Step, Option<int> Weight, Ink Ink) {
    public float Tracking { get; init; }
    public TextCase Case { get; init; } = TextCase.Written;
    public bool Tabular { get; init; }
    public TextFace Face { get; init; } = TextFace.Empty;
}

[SmartEnum]
public sealed partial class TypeRole {
    public static readonly TypeRole Title = new(new TypeStyle(0, (int)SKFontStyleWeight.SemiBold, Ink.Strong));
    public static readonly TypeRole Heading = new(new TypeStyle(1, (int)SKFontStyleWeight.SemiBold, Ink.Strong));
    public static readonly TypeRole Label = new(new TypeStyle(0, None, Ink.Soft));
    public static readonly TypeRole Prose = new(new TypeStyle(1, None, Ink.Strong));
    public static readonly TypeRole Body = new(new TypeStyle(0, None, Ink.Strong));
    public static readonly TypeRole Value = new(new TypeStyle(0, None, Ink.Strong) { Tabular = true });
    public static readonly TypeRole Note = new(new TypeStyle(-1, None, Ink.Soft) { Tabular = true });
    public static readonly TypeRole Reading = new(new TypeStyle(1, (int)SKFontStyleWeight.SemiBold, Ink.Strong) { Tabular = true });
    public static readonly TypeRole Figure = new(new TypeStyle(5, None, Ink.Strong) { Tabular = true });
    public static readonly TypeRole Code = new(new TypeStyle(0, None, Ink.Strong) { Face = TextFace.Tabular });

    public TypeStyle Default { get; }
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
        (Tier.Modal, new TierStyle(new Backdrop.Solid(), Gap.Inset) { Elevation = 1.5f }),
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
    internal Seq<Filter> Effects => this switch {
        Blur blur => blur.Filters,
        Glass glass => glass.Filters,
        Solid => [],
    };

    public sealed record Solid : Backdrop;

    public sealed record Blur(Metric Radius) : Backdrop {
        public double Saturation { get; init; } = 1d;
        public Seq<Filter> Filters { get; init; }
    }

    public sealed record Glass(GlassStyle Style) : Backdrop {
        public Metric Spacing { get; init; } = Gap.Float;
        public Option<float> Refraction { get; init; }
        public Seq<Filter> Filters { get; init; }
    }
}

public sealed record GlassStyle((Vector2 Side, Vector2 End) Light, (Vector2 Side, Vector2 End) Dark) {
    public static GlassStyle Regular { get; } = new(
        (new(0.8266f, 1.2402f), new(0.8822f, 1.1543f)),
        (new(0.3867f, 0.4890f), new(0.5761f, 0.7615f)));

    public static GlassStyle Clear { get; } = new(
        (new(0.7731f, 1.3750f), Vector2.One),
        (new(0.6434f, 1.1787f), Vector2.One));
}
