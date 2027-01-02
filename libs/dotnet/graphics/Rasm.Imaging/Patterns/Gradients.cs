using System.ComponentModel.DataAnnotations;
using System.Drawing;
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
    Angular,
    Box,
}

public sealed record GradientFill(
    GradientKind Kind,
    FieldPlacement Placement,
    [property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)][property: Usual(0.1d, 1.5d)] ShortSideLength Width,
    [property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] ShortSideLength Height,
    ColorRamp Colors) : IEffect<GradientFill> {
    public static GradientFill Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f),
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 0.39d, 0.58d, 0.93d, 0.3d), Fraction.MinValue, Fraction.MaxValue, eased: true));

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Field across = Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitX * Width).Y;
        Field up = Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitY * Height).Y;
        return (Kind switch {
            GradientKind.Linear => Placement.Way(context.Canvas, Vector2.UnitX * -(float)Width, Vector2.UnitX * Width).Y,
            GradientKind.Radial when Width == Height => Placement.Radius(context.Canvas, Vector2.Zero, Vector2.UnitX * Width).Y,
            GradientKind.Radial => Field.Hypot(across, up),
            GradientKind.Angular => Placement.Turn(context.Canvas, Vector2.Zero, -Vector2.UnitX),
            GradientKind.Box => Field.Max(Field.Abs(across), Field.Abs(up)),
        }).Through(Kind is GradientKind.Angular ? Colors.Reversed() : Colors).Map(colors => Some<EffectResult>(new EffectResult.Layer(context.Painted(colors))));
    }
}

public sealed record CornerGradient(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft) : IEffect<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 0.86d, 0.57d, 0.39d, 0.28d), Ramps.Clear,
        new Unicolour(ColourSpace.Rgb, 0.38d, 0.63d, 0.8d, 0.24d), Ramps.Clear);

    public Fraction Ease { get; init; } = Fraction.MaxValue;

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Field across = Field.Of(new field_ramp { basis = field_basis.frame, end = Vector3.UnitX }).Through(Eased);
        Field down = Field.Of(new field_ramp { basis = field_basis.frame, end = Vector3.UnitY }).Through(Eased);
        return Some<EffectResult>(new EffectResult.Layer(context.Painted(Field.Lerp(Between(TopLeft, TopRight), Between(BottomLeft, BottomRight), down))));

        Field Between(Unicolour left, Unicolour right) => across * (Field.Light(right) - Field.Light(left)) + Field.Light(left);

        float Eased(float share) => float.Lerp(share, share * share * share * (10f + share * (6f * share - 15f)), (float)Ease);
    }
}

public sealed record ColorPoint(UnitPoint Position, Unicolour Color) {
    public Vector2 Drift { get; init; }

    internal Vector2 At(double seconds) => new(Reflect(Position.Vector.X + Drift.X * seconds), Reflect(Position.Vector.Y + Drift.Y * seconds));

    private static float Reflect(double phase) => (float)double.Abs(double.Ieee754Remainder(phase, 2d));
}

public sealed record ColorField(Seq<ColorPoint> Points,
    [property: Range(0d, double.PositiveInfinity)][property: Usual(0d, 20d)] float Falloff = 5f,
    [property: Range(0d, double.PositiveInfinity)] float Grain = 0.8f,
    int Seed = 0) : IEffect<ColorField> {
    public static ColorField Default { get; } = new([
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.2f), Fraction.Clamped(0.2f)), new Unicolour(ColourSpace.Rgb, 0.96d, 0.62d, 0.34d, 0.32d)),
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.8f), Fraction.Clamped(0.75f)), new Unicolour(ColourSpace.Rgb, 0.36d, 0.55d, 0.8d, 0.2d)),
    ]);

    public static ColorField AmbientWash { get; } = Default with {
        Points = Default.Points.Map(static (point, index) => point with { Drift = new Vector2(0.04f, -0.025f) * (index is 0 ? 1f : -1f) }),
    };

    public Option<Field> Streak { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Streak.IsSome || Points.Exists(static point => point.Drift != Vector2.Zero) ? Clock.Needs : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from stated in Fault.Unless(!Points.IsEmpty, ImagingReason.Range, nameof(Points))
           let time = Clock.At(context).Held.TotalSeconds
           let points = Points.Map(point => (point.At(time), Gamut.StandardRgb.Linear(point.Color))).Strict()
           let layer = new ColorFieldLayer(points, Falloff, Grain, context.Seeded(Seed)) { Window = context.Window, Streak = Streak, Time = (float)time }
           select Some<EffectResult>(new EffectResult.Layer(context.Generated(layer).Converted(ColorEncoding.LinearSrgb, context.Encoding)));
}

public sealed record ColorFieldLayer(Seq<(Vector2 At, Vector4 Light)> Points, float Falloff, float Grain, HashSeed Seed) : PictureGenerator {
    public Option<Field> Streak { get; init; }
    public float Time { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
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

    public static float Share(float value, float low, float high)
        => low == high ? (value >= high ? 1f : 0f) : float.Clamp((value - low) / (high - low), 0f, 1f);

    private static ColorRamp.Smooth Linear(params Seq<RampStop> stops) => new(stops) { Space = ColourSpace.RgbLinear };
}
