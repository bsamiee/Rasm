using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class HueRange {
    public static HueRange Open { get; } = Create(Vector3.Zero, Vector3.PositiveInfinity, Vector3.Zero);

    public Vector3 Center { get; }
    public Vector3 Width { get; }
    public Vector3 Softness { get; }

    public static bool HasHue(Vector3 light)
        => Vector3.AllWhereAllBitsSet(Vector3.IsFinite(light))
            && Vector3.Max(light, Vector3.Zero) is var rgb
            && float.Max(rgb.X, float.Max(rgb.Y, rgb.Z)) is > 0f and var peak
            && peak - float.Min(rgb.X, float.Min(rgb.Y, rgb.Z)) > peak / 100f;

    public static Fin<HueRange> Screen(Vector3 light, float tolerance = 0.18f, float softness = 0.12f)
        => Centered(light, Vector3.UnitY).Bind(Fin<HueRange> (center) => TryCreate(
            center, new(tolerance, 1.36f, float.PositiveInfinity), new(softness, 0.22f, 0f), out HueRange? made, out Fault<ImagingReason>? fault) ? made : fault);

    public Fin<HueRange> Around(Vector3 light) => Centered(light, Center).Map(center => center == Center ? this : new HueRange(center, Width, Softness));

    private static Fin<Vector3> Centered(Vector3 light, Vector3 center)
        => light switch {
            var rgb when !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(rgb)) => Fault.Of(ImagingReason.Range, light),
            var rgb when rgb.X == rgb.Y && rgb.Y == rgb.Z => center,
            var rgb => center with { X = (float)((new Unicolour(ColourSpace.Rgb, rgb.X, rgb.Y, rgb.Z).Hsb.H / 360d + 1d / 6d) % 1d) },
        };

    [Description("The range as masks over a picture in the signal of a style")]
    public Seq<Mask> Selection(GradingStyle style, Gamut working) {
        bool encoded = style.Encoding.IsSome;
        return Seq(
            Window(new MaskKey(imaging_measure.hue), Center.X, Width.X, Softness.X),
            Window(new MaskKey(encoded ? imaging_measure.relative_colorfulness : imaging_measure.colorfulness), Center.Y, Width.Y, Softness.Y, scale: 1f / style.SaturationScale),
            Window(new MaskKey(imaging_measure.light) { Stops = encoded }, Center.Z, Width.Z, Softness.Z, offset: encoded ? float.Log2(Metering.MiddleGray) : 0f))
            .Somes().Map(key => new Mask(MaskOperation.Multiply, key with { Axis = working.Luminance }, None, Inverted: false)).Strict();

        static Option<MaskKey> Window(MaskKey key, float center, float width, float softness, float scale = 1f, float offset = 0f)
            => float.IsPositiveInfinity(width) ? None : key with {
                Levels = Some(new LevelRange((center - (width + softness) * 0.5f) * scale + offset, (center + (width + softness) * 0.5f) * scale + offset)),
                Softness = softness * 0.5f * scale,
            };
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Vector3 center, ref Vector3 width, ref Vector3 softness)
        => validationError = Vector3.AllWhereAllBitsSet(Vector3.IsFinite(center) & Vector3.GreaterThanOrEqual(width, Vector3.Zero)
                & Vector3.IsFinite(softness) & Vector3.GreaterThanOrEqual(softness, Vector3.Zero))
            ? null
            : Fault.Of(ImagingReason.Range, (center, width, softness));
}

public sealed record SelectiveColor(
    HueRange Range,
    UnitsNet.Angle Shift = default,
    [property: Range(0f, 4f), Usual(0d, 2d)] float Saturation = 1f,
    [property: Description("Stops of light inside the range")][property: Range(-4f, 4f)] float Exposure = 0f) : IEffect<SelectiveColor>, IDomains<SelectiveColor> {
    public static SelectiveColor Default { get; } = new(HueRange.Open);

    public static SelectiveColor HueIsolation { get; } = Default with { Isolated = true };

    public static Seq<DomainRule<SelectiveColor>> Domains { get; } =
        [DomainRule.Of(static (SelectiveColor state) => state.Shift, static _ => Scale.Angle.Within(-double.Pi, double.Pi) with { Curve = new ScaleCurve.Periodic(double.Tau) })];

    [Description("Dye added to the colors' own, 1 for twice as much and -1 for none. A gray holds no dye and stays")]
    [Range(-1f, 8f), Usual(-1d, 2d)] public float Density { get; init; }

    [Description("Color the range is mixed toward, as far as it is opaque")]
    public Option<Unicolour> Tint { get; init; }

    [Description("Turns and scales chroma in Oklab, where a hue stays itself as chroma rises")]
    public bool Perceived { get; init; }

    [Description("Shows every other color in gray")]
    public bool Isolated { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorTransform.HueRange held = new(Range, GradingStyle.Linear, context.Working);
        ColorTransform.HueRange graded = held with {
            Shift = (float)Shift.Revolutions,
            Saturation = Saturation,
            Gain = float.Exp2(Exposure),
            Density = Density,
            Tint = Tint.Map(context.Working.Linear).IfNone(Vector4.Zero),
        };
        Seq<ColorTransform> steps = [
            .. Isolated && Range.Width != Vector3.PositiveInfinity ? Seq<ColorTransform>(held with { Isolated = true }) : [],
            .. graded == held ? [] : Seq<ColorTransform>(graded with { Perceived = Perceived }),
        ];
        return EffectResult.Graded(input, steps.IsEmpty ? None : Some(ColorTransform.Of(steps)));
    }

    public Option<Func<Vector3, Fin<SelectiveColor>>> AroundHue()
        => Some<Func<Vector3, Fin<SelectiveColor>>>(light => Range.Around(light).Map(range => this with { Range = range }));
}

public sealed record InkAdjustment(InkFamilies Inks, [property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Amount = 1f) : IEffect<InkAdjustment> {
    public static InkAdjustment Default { get; } = new(new InkFamilies(toSeq(Range(0, 6)).Map(static family => (family / 6f, default(InkChange)))));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        InkChange Shared(InkChange change) => new(Amount * change.Ink, Amount * change.Black);
        InkFamilies inks = Inks with {
            Hues = Inks.Hues.Map(hue => (hue.Center, Shared(hue.Change))),
            Whites = Shared(Inks.Whites),
            Neutrals = Shared(Inks.Neutrals),
            Blacks = Shared(Inks.Blacks),
        };
        return inks.Hues.Map(static hue => hue.Change).Append([inks.Whites, inks.Neutrals, inks.Blacks]).ForAll(static change => change == default) ? Option<EffectResult>.None
            : EffectResult.Graded(input, new ColorTransform.SelectiveColor(inks, Vector3.Zero, 0f, context.Working));
    }
}
