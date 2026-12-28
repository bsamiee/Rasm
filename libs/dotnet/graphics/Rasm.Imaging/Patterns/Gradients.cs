using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GradientKind {
    Linear,
    Radial,
    [Description("Around the center, from the left counterclockwise")] Angular,
    Box,
}

public sealed record GradientFill(
    GradientKind Kind,
    FieldPlacement Placement,
    [property: Description("Distance across from the center where the ramp ends, half the span of a linear ramp")][property: Usual(0.1d, 1.5d)] ShortSideLength Width,
    [property: Description("Distance down from the center where a radial or box ramp ends")] ShortSideLength Height,
    ColorRamp Colors) : IEffect<GradientFill> {
    public static GradientFill Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f),
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 0.39d, 0.58d, 0.93d, 0.3d), Fraction.MinValue, Fraction.MaxValue, eased: true));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from sized in Fault.Unless(Width > 0f && Height > 0f, ImagingReason.Range, (Width, Height))
           from colors in FieldAnswer.Of(Kind is GradientKind.Angular ? Colors.Reversed() : Colors)
           let field = Kind switch {
               GradientKind.Linear => Placement.Way(context.Canvas, Vector2.UnitX * -(float)Width, Vector2.UnitX * Width),
               GradientKind.Radial when Width == Height => Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitX * Width, field_ramp_shape.radial),
               GradientKind.Radial => Across(context).Combined(field_operation.length, Up(context), field_lane.y, field_lane.y),
               GradientKind.Angular => Placement.Way(context.Canvas, Vector2.Zero, -Vector2.UnitX, field_ramp_shape.conic),
               GradientKind.Box => Across(context).Combined(field_operation.apart, 0f, field_lane.y).Combined(field_operation.greatest, Up(context).Combined(field_operation.apart, 0f, field_lane.y)),
           }
           select Some<EffectResult>(new EffectResult.Layer(context.Painted(field.Through(colors, field_lane.y))));

    private Field Across(EffectContext context) => Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitX * Width);

    private Field Up(EffectContext context) => Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitY * Height);
}

public sealed record CornerGradient(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft) : IEffect<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 0.86d, 0.57d, 0.39d, 0.28d), Ramps.Clear,
        new Unicolour(ColourSpace.Rgb, 0.38d, 0.63d, 0.8d, 0.24d), Ramps.Clear);

    [Description("Share of quintic easing in the blend between corners")]
    public Fraction Ease { get; init; } = Fraction.MaxValue;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Field across = Field.Of(new field_ramp { basis = field_basis.frame, end = Vector3.UnitX });
        Field down = Field.Of(new field_ramp { basis = field_basis.frame, end = Vector3.UnitY });
        return Some<EffectResult>(new EffectResult.Layer(context.Painted(
            across.Through(Between(TopLeft, TopRight)).Combined(field_operation.over, across.Through(Between(BottomLeft, BottomRight)), within: down.Through(FieldAnswer.Curved(Eased))))));

        FieldAnswer Between(Unicolour from, Unicolour to)
            => new(FieldAnswer.Curved(Eased).Knots.Map(knot => knot with { value = Vector4.Lerp(FieldAnswer.Light(from), FieldAnswer.Light(to), knot.value.X) }).Strict());

        float Eased(float share) => float.Lerp(share, share * share * share * (10f + share * (6f * share - 15f)), (float)Ease);
    }
}

public sealed record ColorPoint(UnitPoint Position, Unicolour Color) {
    public Vector2 Drift { get; init; }

    internal Vector2 At(double seconds) => new(Reflect(Position.Vector.X + Drift.X * seconds), Reflect(Position.Vector.Y + Drift.Y * seconds));

    private static float Reflect(double phase) => (float)double.Abs(double.Ieee754Remainder(phase, 2d));
}

public sealed record ColorField(Seq<ColorPoint> Points,
    [property: Description("Strength of the Gaussian falloff per squared short side")][property: Usual(0d, 20d)] float Falloff = 5f,
    [property: Description("Dither amplitude in 8-bit code steps")] float Grain = 0.8f,
    int Seed = 0) : IEffect<ColorField> {
    public static ColorField Default { get; } = new([
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.2f), Fraction.Clamped(0.2f)), new Unicolour(ColourSpace.Rgb, 0.96d, 0.62d, 0.34d, 0.32d)),
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.8f), Fraction.Clamped(0.75f)), new Unicolour(ColourSpace.Rgb, 0.36d, 0.55d, 0.8d, 0.2d)),
    ]);

    public static ColorField AmbientWash { get; } = Default with {
        Points = Default.Points.Map(static (point, index) => point with { Drift = new Vector2(0.04f, -0.025f) * (index is 0 ? 1f : -1f) }),
    };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Points.Exists(static point => point.Drift != Vector2.Zero) ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from values in Fault.Unless(!Points.IsEmpty && Falloff >= 0f && float.IsFinite(Falloff) && float.IsFinite(Grain) && Grain >= 0f
                && Points.ForAll(static point => float.IsFinite(point.Drift.X) && float.IsFinite(point.Drift.Y)), ImagingReason.Range, (Falloff, Grain))
           let time = Clock.At(context).Held.TotalSeconds
           select Some(context.Layer(
               new ProceduralField.ColorFieldLayer(Points.Map(point => (point.At(time), Gamut.StandardRgb.Linear(point.Color))).Strict(), Falloff, Grain, context.Seeded(Seed)) { Window = context.Window },
               layer => layer.Converted(ColorEncoding.LinearSrgb, context.Encoding)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Ramps {
    internal static Unicolour Clear { get; } = new(ColourSpace.Rgb, 0d, 0d, 0d, 0d);

    public static ColorRamp White { get; } = Solid(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d));

    public static ColorRamp Grayscale { get; } =
        Linear(new RampStop(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Fraction.MinValue),
            new RampStop(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), Fraction.MaxValue));

    public static ColorRamp Solid(Unicolour color) => Linear(new RampStop(color, Fraction.MinValue));

    public static ColorRamp Threshold(Unicolour color, Fraction low, Fraction high, bool eased = false)
        => Linear(new RampStop(color.WithAlpha(0d), low),
            new RampStop(color, high)) with { Easing = eased ? Easing.Smoothstep : Easing.Linear };

    public static ColorRamp Sampled(Func<Fraction, Unicolour> color, params ReadOnlySpan<float> at)
        => Linear([.. at.ToArray().Select(Fraction.Clamped).Select(position => new RampStop(color(position), position))]);

    internal static ColorRamp Between(Unicolour low, Unicolour high, params ReadOnlySpan<float> positions)
        => Sampled(at => low.Mix(high, ColourSpace.RgbLinear, at), positions.IsEmpty ? [0f, 1f] : positions);

    internal static ColorRamp Stops(params Seq<(float Position, Unicolour Color)> stops)
        => Linear(stops.Map(static stop => new RampStop(stop.Color, Fraction.Clamped(stop.Position))));

    public static float Share(float value, float low, float high) => float.Clamp((value - low) / (high - low), 0f, 1f);

    private static ColorRamp.Smooth Linear(params Seq<RampStop> stops) => new(stops) { Space = ColourSpace.RgbLinear };
}
