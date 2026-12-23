using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Ramps {
    internal static Unicolour Clear { get; } = new(ColourSpace.Rgb, 0d, 0d, 0d, 0d);

    public static ColorRamp White { get; } = Solid(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d));

    public static ColorRamp Grayscale { get; } =
        Linear(new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d)), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d)), Fraction.MaxValue));

    public static ColorRamp Solid(Unicolour color) => Linear(new Stop(new ColorValue.Fixed(color), Fraction.MinValue));

    public static ColorRamp Threshold(Unicolour color, Fraction low, Fraction high, bool eased = false)
        => Linear(new Stop(new ColorValue.Fixed(color) { Alpha = Fraction.MinValue }, low),
            new Stop(new ColorValue.Fixed(color), high)) with { Easing = eased ? Easing.Smoothstep : Easing.Linear };

    public static ColorRamp Sampled(Func<Fraction, Unicolour> color, params ReadOnlySpan<float> at)
        => Linear([.. at.ToArray().Select(Fraction.Clamped).Select(position => new Stop(new ColorValue.Fixed(color(position)), position))]);

    internal static ColorRamp Between(Unicolour low, Unicolour high, params ReadOnlySpan<float> positions)
        => Sampled(at => low.Mix(high, ColourSpace.RgbLinear, at), positions.IsEmpty ? [0f, 1f] : positions);

    internal static ColorRamp Stops(params Seq<(float Position, Unicolour Color)> stops)
        => Linear(stops.Map(static stop => new Stop(new ColorValue.Fixed(stop.Color), Fraction.Clamped(stop.Position))));

    public static float Share(float value, float low, float high) => float.Clamp((value - low) / (high - low), 0f, 1f);

    private static ColorRamp.Smooth Linear(params Seq<Stop> stops) => new(stops) { Space = ColourSpace.RgbLinear };
}
