using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GradientFill(
    GradientKind Kind,
    FieldPlacement Placement,
    [property: Description("Distance across from the center where the ramp ends, half the span of a linear ramp")] ShortSideLength Width,
    [property: Description("Distance down from the center where a radial or box ramp ends")] ShortSideLength Height,
    ColorRamp Colors) : IEffect<GradientFill>, IDomains<GradientFill> {
    public static Seq<DomainRule<GradientFill>> Domains { get; } = [
        DomainRule.Of(static (GradientFill state) => state.Width, static _ => Scale.Free with { Usual = Some((0.1d, 1.5d)) }),
    ];

    public static GradientFill Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f),
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 0.39d, 0.58d, 0.93d, 0.3d), Fraction.MinValue, Fraction.MaxValue, eased: true));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from sized in Fault.Unless(Width > 0f && Height > 0f, ImagingReason.Range, (Width, Height))
           from colors in RampTable.Integral(Colors, context.Working)
           select Some(context.Layer(new ProceduralField.RampGradient(colors, context.Encoding, Kind, context.Frame(Placement), new Vector2(Width, Height))));
}

public sealed record CornerGradient(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft) : IEffect<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 0.86d, 0.57d, 0.39d, 0.28d), Ramps.Clear,
        new Unicolour(ColourSpace.Rgb, 0.38d, 0.63d, 0.8d, 0.24d), Ramps.Clear);

    [Description("Share of quintic easing in the blend between corners")]
    public Fraction Ease { get; init; } = Fraction.MaxValue;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some(context.Layer(new ProceduralField.CornerColors(TopLeft, TopRight, BottomRight, BottomLeft, (float)Ease, context.Encoding)));
}
