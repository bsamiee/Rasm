using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Motion;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Blackbody(UnitsNet.Temperature Cool, UnitsNet.Temperature Hot) {
    private static readonly Func<(Blackbody Body, Gamut Gamut), RampTable> s_glow = memo(static ((Blackbody Body, Gamut Gamut) key) =>
        RampTable.Glow(key.Body.Cool, key.Body.Hot, key.Gamut, RampSampling.Endpoint, 257).ThrowIfFail());

    public static Blackbody Default { get; } = new(UnitsNet.Temperature.FromKelvins(800d), UnitsNet.Temperature.FromKelvins(2000d));

    public RampTable Glow(Gamut gamut) => s_glow((this, gamut));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Ramps {
    public static ColorRamp White { get; } = Solid(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d));

    public static ColorRamp Grayscale { get; } =
        Linear(new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d)), Fraction.MinValue), new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d)), Fraction.MaxValue));

    public static ColorRamp Solid(Unicolour color) => Linear(new Stop(new ColorValue.Fixed(color), Fraction.MinValue));

    public static ColorRamp Threshold(Unicolour color, Fraction low, Fraction high, bool eased = false)
        => Linear(new Stop(new ColorValue.Fixed(color) { Alpha = Fraction.MinValue }, low), new Stop(new ColorValue.Fixed(color), high)) with { Easing = eased ? Easing.Smoothstep : Easing.Linear };

    public static ColorRamp Sampled(Func<Fraction, Unicolour> color, params ReadOnlySpan<float> at)
        => Linear([.. at.ToArray().Select(Fraction.Clamped).Select(position => new Stop(new ColorValue.Fixed(color(position)), position))]);

    public static float Share(float value, float low, float high) => float.Clamp((value - low) / (high - low), 0f, 1f);

    private static ColorRamp.Smooth Linear(params Seq<Stop> stops) => new(stops) { Space = ColourSpace.RgbLinear };
}
