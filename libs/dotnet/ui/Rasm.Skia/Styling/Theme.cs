using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Typography;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Theme(ColorScheme ColorScheme, Metrics Metrics, TypeScale TypeScale, Rounding Rounding) {
    public Elevation Elevation { get; init; } = new(Drop: 0.1f, Spread: 0.35f, Strength: 0.24f);
    public Timing Timing { get; init; } = new();
    public MotionLevel Motion { get; init; } = MotionLevel.Full;
    public IconFamily Icons { get; init; } = IconFamily.Lucide;
    public HashMap<Tier, TierStyle> Tiers { get; init; } = TierStyle.Standard;
    public StyleSheet Rules { get; init; } = StyleSheet.Empty;

    public static Theme Of(HostAppearance host)
        => new(host.ColorScheme, new Metrics(host.ControlHeight),
            new TypeScale(host.Face, host.TextSize).Styled(TypeRole.Code, style => style with { Face = host.CodeFace }),
            new Rounding(host.CornerShare));

    public static Theme Neutral(Theme host)
        => host with {
            ColorScheme = (host.ColorScheme.Dark
                ? host.ColorScheme with { Ground = new Unicolour("#2D2D2D"), Ink = Css.Gainsboro }
                : host.ColorScheme with { Ground = new Unicolour("#EBEBEB"), Ink = new Unicolour("#282828") }) with { Accent = Css.RoyalBlue },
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

    public Fin<SolvedTheme> Solved(HostAppearance host) {
        (double Strong, double Soft, double Mark) floors = host.Choices.Contains(DisplayChoice.MoreContrast) ? ColorScheme.MoreContrast : ColorScheme.Contrast;
        (float Size, double Scale, float Control, double Steps, float Share) tokens = (TypeScale.Size, TypeScale.Ratio, Metrics.Control, Metrics.Ratio, Rounding.Share);
        HashMap<TypeRole, SolvedType> types = toHashMap(toSeq(TypeRole.Items).Map(role => (role, TypeScale.Solved(TypeScale.Styled(role)))));
        return (
            Fault.Unless(Tiers.Values.All(static tier => (float)tier.Least <= (float)tier.Most && tier.LightThreshold is >= 0d and <= 1d
                && tier.Elevation is >= 0f and < float.PositiveInfinity
                && tier.AccentFloor.ForAll(static ratio => ratio is >= 1d and <= 21d) && tier.MarkFloor.ForAll(static ratio => ratio is >= 1d and <= 21d)
                && tier.Surface.ForAll(FiniteColor) && tier.LightSurface.ForAll(FiniteColor) && tier.MarkSurface.ForAll(FiniteColor)), SkiaReason.Range, Tiers),
            Fault.Unless(floors is ( >= 1d and <= 21d, >= 1d and <= 21d, >= 1d and <= 21d)
                && Seq(ColorScheme.Ground, ColorScheme.Ink, ColorScheme.Accent).ForAll(FiniteColor) && double.IsFinite(ColorScheme.Distinction)
                && double.IsFinite(ColorScheme.Good.Degrees) && double.IsFinite(ColorScheme.Warning.Degrees) && double.IsFinite(ColorScheme.Failed.Degrees)
                && ColorScheme.Changed.ForAll(static angle => double.IsFinite(angle.Degrees))
                && Elevation is { Drop: >= 0f and < float.PositiveInfinity, Spread: >= 0f and < float.PositiveInfinity, Strength: >= 0f and <= 1f },
                SkiaReason.Range, (ColorScheme, Elevation)),
            Fault.Unless(tokens is ( > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity,
                > 0f and < float.PositiveInfinity, > 0d and < double.PositiveInfinity, >= 0f and < float.PositiveInfinity), SkiaReason.Range, tokens),
            Fault.Unless(types.Values.All(static style => style.Size is > 0f and < float.PositiveInfinity && float.IsFinite(style.Tracking)
                && style.Face.LetterSpacing.ForAll(float.IsFinite) && style.Face.LineHeight.ForAll(static height => height is > 0f and < float.PositiveInfinity)),
                SkiaReason.Range, TypeScale),
            Fault.Unless((Metrics.First, Metrics.Icon, Metrics.Label, Metrics.Compact) is ( >= 0d and < double.PositiveInfinity, >= 0d and < double.PositiveInfinity,
                    >= 0d and < double.PositiveInfinity, >= 0d and < double.PositiveInfinity)
                && Metrics.Stated.Values.All(static points => points is >= 0f and < float.PositiveInfinity), SkiaReason.Range, Metrics))
            .Apply(static (_, _, _, _, _) => unit).As().Bind(_ => types[TypeRole.Label].Stem(host.Shaping).Map(stem => new SolvedTheme(this, host, floors, types, stem)));
    }

    private static bool FiniteColor(Unicolour color) => double.IsFinite(color.RelativeLuminance);

    internal HashMap<Ink, Unicolour> InksOver(Unicolour seed, Unicolour ground, (double Darkest, double Lightest) beneath, (double Strong, double Soft, double Mark) floors) {
        Unicolour strong = PaneColors.Adjusted(seed.WithAlpha(1d), beneath, floors.Strong, ColorScheme.Gamut).Shade;
        return [(Ink.Strong, strong), (Ink.Soft, Floored(floors.Soft)), (Ink.Mark, Floored(floors.Mark)), (Ink.Faint, strong.WithAlpha((float)ColorScheme.Faint))];

        Unicolour Floored(double floor)
            => PaneColors.Contrast(strong.RelativeLuminance, beneath) > floor && PaneColors.Contrast(ground.RelativeLuminance, beneath) < floor
                ? PaneColors.Passing(share => PaneColors.Contrast(Mixed(share).RelativeLuminance, beneath) - floor, 1d, 0d).Map(Mixed).IfNone(strong)
                : PaneColors.Adjusted(strong, beneath, floor, ColorScheme.Gamut).Shade;

        Unicolour Mixed(double share) => strong.Mix(ground, ColourSpace.Oklab, share, premultiplyAlpha: false).MapToRgbGamut();
    }

    internal (double Resting, double Hover, double Press) FillsOver(Unicolour ink, Unicolour ground, (double Darkest, double Lightest) beneath, double floor) {
        double luminance = ink.RelativeLuminance;
        double contrast = PaneColors.Contrast(luminance, beneath);
        double limit = contrast >= floor && floor > 1d ? (contrast - floor) / ((contrast - 1d) * (luminance > beneath.Lightest ? floor : 1d)) : 1d;
        return (Filled(ColorScheme.Fills.Resting), Filled(ColorScheme.Fills.Hover), Filled(ColorScheme.Fills.Press));

        double Filled(int steps) => steps <= 0 || ColorScheme.Distinction <= 0d ? 0d
            : PaneColors.Passing(alpha => ink.WithAlpha(alpha).Blend(ground, BlendMode.Normal).Difference(ground, DeltaE.Ok) - steps * ColorScheme.Distinction, 0d, limit)
                .IfNone(limit);
    }
}

public sealed record Elevation(float Drop, float Spread, float Strength) {
    public Seq<(float Drop, float Blur, Fraction Strength)> Layers { get; init; } = [(0.35f, 0.25f, Fraction.Create(0.45f)), (1f, 1f, Fraction.MaxValue)];

    public Seq<Shadow> Shadows(float level, float control, Option<ColorValue> color = default)
        => (Depth: level * control, Drop, Spread, Strength) switch {
            ( > 0f and < float.PositiveInfinity and var depth, >= 0f and < float.PositiveInfinity, >= 0f and < float.PositiveInfinity, > 0f and <= 1f)
                when level > 0f && color.IfNone(static () => new ColorValue.Fixed(Css.Black)) is var tint
                => Layers.Map(layer => new Shadow(tint with { Alpha = Fraction.Clamped((float)tint.Alpha * Strength * (float)layer.Strength) },
                    Spread * depth * layer.Blur) { Y = Drop * depth * layer.Drop }),
            _ => [],
        };
}

public sealed record ColorScheme(Unicolour Ground, Unicolour Ink, Unicolour Accent) {
    private static readonly Seq<Unicolour> s_categorical = Seq("#0072B2", "#E69F00", "#009E73", "#CC79A7",
        "#56B4E9", "#D55E00", "#F0E442", "#999999").Map(static hex => new Unicolour(hex)).Strict();

    public Option<Angle> Changed { get; init; }
    public Angle Good { get; init; } = Angle.FromDegrees(150d);
    public Angle Warning { get; init; } = Angle.FromDegrees(64d);
    public Angle Failed { get; init; } = Angle.FromDegrees(29d);
    public (double Strong, double Soft, double Mark) Contrast { get; init; } = (7d, 4.5d, 3d);
    public (double Strong, double Soft, double Mark) MoreContrast { get; init; } = (10d, 7d, 4.5d);
    public double Distinction { get; init; } = 0.02d;
    public (int Resting, int Hover, int Press) Fills { get; init; } = (2, 4, 6);
    public Fraction Faint { get; init; } = Fraction.Create(0.38f);
    public Configuration Gamut { get; init; } = Configuration.Default;
    public Seq<Unicolour> Categorical { get; init; } = s_categorical;

    public bool Dark => Ground.Oklch.L < Ink.Oklch.L;
}

[SmartEnum]
public sealed partial class HueRole {
    public static readonly HueRole Accent = new(static (colors, scheme, tint)
        => tint.Filter(held => !double.IsFinite(scheme.Accent.Oklch.H) || !held.Equals(Angle.FromDegrees(scheme.Accent.Oklch.H)))
            .Map(colors.Hued).IfNone(colors.Accent));
    public static readonly HueRole Mark = new(static (colors, _, _) => colors.Mark);
    public static readonly HueRole Changed = new(static (colors, scheme, tint) => (scheme.Changed | tint).Map(colors.Hued).IfNone(colors.Accent));
    public static readonly HueRole Good = new(static (colors, scheme, _) => colors.Hued(scheme.Good));
    public static readonly HueRole Warning = new(static (colors, scheme, _) => colors.Hued(scheme.Warning));
    public static readonly HueRole Failed = new(static (colors, scheme, _) => colors.Hued(scheme.Failed));

    [UseDelegateFromConstructor]
    internal partial Unicolour Resolved(PaneColors colors, ColorScheme scheme, Option<Angle> tint);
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

    public float Points(Gap gap) => Stated.Find(gap).IfNone(() => (float)(Control * First * double.Pow(Ratio, gap.Step)));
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

public sealed record StyleLength(float Points = 0f) {
    public float Points { get; init => field = Ranged(value); } = Ranged(Points);
    public float Controls { get; init => field = Ranged(value); }
    public float Icons { get; init => field = Ranged(value); }
    public float Stems { get; init => field = Ranged(value); }
    public HashMap<Gap, float> Gaps { get; init => field = value.Map(Ranged); }

    public static implicit operator StyleLength(Gap gap) => new() { Gaps = [(gap, 1f)] };

    [MethodShape]
    public static Fin<StyleLength> Validated(float points) => Checked(points).Map(static length => new StyleLength(length));

    internal StyleLength Scaled(float share) => this with { Controls = Controls * share, Icons = Icons * share, Gaps = Gaps.Map(times => times * share) };

    private static float Ranged(float length) => Checked(length).ThrowIfFail();

    private static Fin<float> Checked(float length) => Fault.Unless(length is >= 0f and < float.PositiveInfinity, SkiaReason.Range, length).Map(_ => length);
}

public sealed record Rounding(float Share) {
    public static Rounding Standard { get; } = new(0.25f);

    public Option<StyleLength> Most { get; init; }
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
    public double Tightening { get; init; } = 0.03d;
    public HashMap<TypeRole, TypeStyle> Stated { get; init; }

    public TypeStyle Styled(TypeRole role) => Stated.Find(role).IfNone(role.Default);

    public TypeScale Styled(TypeRole role, Func<TypeStyle, TypeStyle> change) => this with { Stated = Stated.AddOrUpdate(role, change(Styled(role))) };

    internal SolvedType Solved(TypeStyle style) {
        float body = Face.Size.IfNone(Size);
        float size = style.Face.Size.IfNone(() => (float)(body * double.Pow(Ratio, style.Step)));
        TextFace face = (style.Tabular ? TextFace.Tabular : TextFace.Empty)
            .Combine(Face)
            .Combine(new TextFace { Weight = style.Weight.Map(static weight => (SKFontStyleWeight)weight) })
            .Combine(style.Face);
        return new(face with { Size = size }, size, style.Ink, style.Tracking + (float)(Tightening * ((double)body / size - 1d)), style.Case);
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
    public static readonly TypeRole Prose = new(new TypeStyle(1, None, Ink.Strong) { Face = new TextFace { LineHeight = 1.25f } });
    public static readonly TypeRole Body = new(new TypeStyle(0, None, Ink.Strong));
    public static readonly TypeRole Value = new(new TypeStyle(0, None, Ink.Strong) { Tabular = true });
    public static readonly TypeRole Note = new(new TypeStyle(-1, None, Ink.Soft) { Tabular = true });
    public static readonly TypeRole Reading = new(new TypeStyle(1, (int)SKFontStyleWeight.SemiBold, Ink.Strong) { Tabular = true });
    public static readonly TypeRole Figure = new(new TypeStyle(5, None, Ink.Strong) { Tabular = true });
    public static readonly TypeRole Code = new(new TypeStyle(0, None, Ink.Strong) { Tabular = true });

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

public sealed record TierStyle(Backdrop Backdrop, StyleLength Inset) {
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

    public TierStyle Translucent(Backdrop backdrop, Unicolour surface, Unicolour lightSurface)
        => this with {
            Backdrop = backdrop,
            Surface = surface,
            LightSurface = lightSurface,
            LightOpacity = Fraction.Create(0.62f),
            Least = Fraction.Create(0.42f),
            Most = Fraction.Create(0.8f),
        };
}

public closed record Backdrop {
    public sealed record Solid : Backdrop;

    public sealed record Blur(StyleLength Radius) : Backdrop {
        public double Saturation { get; init; } = 1d;
        public Seq<Filter> Filters { get; init; }
    }

    public sealed record Glass(GlassStyle Style) : Backdrop {
        public StyleLength Spacing { get; init; } = Gap.Float;
        public Option<GlassSheet> Sheet { get; init; }
        public Seq<Filter> Filters { get; init; }
    }

    internal Seq<Filter> Effects => this switch {
        Blur { Saturation: not 1d and var saturation } blur
            => Filter.Css.Validated(FilterFunction.Saturate, (float)saturation).Map(static Filter (css) => css).ToOption().ToSeq() + blur.Filters,
        Blur blur => blur.Filters,
        Glass glass => glass.Sheet.Map(static sheet => sheet.Effects).IfNone([]) + glass.Filters,
        Solid => [],
    };
}

public sealed record GlassSheet {
    public float Thickness { get; init => field = float.MaxNumber(0f, value); } = 6f;
    public float Distance { get; init => field = float.MaxNumber(0f, value); }
    public float Radius { get; init => field = float.MaxNumber(0f, value); }
    public float BackRadius { get; init => field = float.MaxNumber(0f, value); }
    public float Index { get; init => field = float.MaxNumber(1f, value); } = 1.5f;
    public float Dispersion { get; init => field = float.MaxNumber(0f, value); }
    public Option<ColorValue> Tint { get; init; }
    public float Saturation { get; init => field = float.MaxNumber(0f, value); } = 1f;
    public float Brightness { get; init => field = float.MaxNumber(0f, value); } = 1f;
    public Fraction Legibility { get; init; }
    public (float Least, Fraction Share) Bezel { get; init; } = (4f, Fraction.Half);
    public float Rise { get; init => field = float.MaxNumber(0f, value); } = 3f;
    public float Dome { get; init => field = float.MaxNumber(0f, value); }
    public Seq<Lamp> Lamps { get; init; }
    public Fraction Room { get; init; } = Fraction.MaxValue;
    public Fraction Surroundings { get; init; }

    internal Seq<Filter> Effects
        => Seq((Function: FilterFunction.Blur, Amount: float.Max(Radius, BackRadius), Neutral: 0f),
                (Function: FilterFunction.Saturate, Amount: Saturation, Neutral: 1f),
                (Function: FilterFunction.Brightness, Amount: Brightness, Neutral: 1f))
            .Filter(static row => row.Amount.CompareTo(row.Neutral) is not 0)
            .Choose(static row => Filter.Css.Validated(row.Function, row.Amount).Map(static Filter (css) => css).ToOption()).Strict();

    internal bool Mirrors => Room > Fraction.MinValue;

    internal float Rim(float corner) => float.Max(1f, float.MaxNumber(Bezel.Least, (float)Bezel.Share * corner));

    internal float Slope(float corner) => float.Min(Rise, Thickness) / Rim(corner);

    internal float Bend(float corner)
        => Slope(corner) * (Thickness * (1f - 1f / Index) + Distance * (Index - 1f)) * (1f - (float)Legibility);
}

public closed record Lamp(UnitPoint At) {
    public sealed record Sphere(UnitPoint At) : Lamp(At) {
        public float Radius { get; init => field = float.MaxNumber(0f, value); } = 24f;
    }

    public sealed record Panel(UnitPoint At, SKSize Size, UnitPoint Faces) : Lamp(At);

    public float Height { get; init => field = float.MaxNumber(0f, value); } = 80f;
    public Unicolour Color { get; init; } = Css.White;
    public float Strength { get; init => field = float.MaxNumber(0f, value); } = 1f;

    internal float Reach => this switch {
        Sphere sphere => sphere.Radius,
        Panel panel => float.Sqrt(panel.Size.Width * panel.Size.Height) / 2f,
    };
}

public sealed record GlassStyle((Vector2 Side, Vector2 End) Light, (Vector2 Side, Vector2 End) Dark) {
    public static GlassStyle Regular { get; } = new((new(0.8266f, 1.2402f), new(0.8822f, 1.1543f)), (new(0.3867f, 0.4890f), new(0.5761f, 0.7615f)));
    public static GlassStyle Clear { get; } = new((new(0.7731f, 1.3750f), Vector2.One), (new(0.6434f, 1.1787f), Vector2.One));
}
