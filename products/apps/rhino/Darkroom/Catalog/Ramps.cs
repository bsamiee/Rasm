using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Blackbody(double Cool, double Hot) {
    private static readonly Func<(Blackbody Body, Gamut Working), ColorRamp> s_glow = memo(static ((Blackbody Body, Gamut Working) key) =>
        ColorRamp.Sampled(RampSampling.Endpoint, RampTables.Samples, position =>
            new Wacton.Unicolour.Temperature(double.Lerp(key.Body.Cool, key.Body.Hot, position)).Emission(key.Working).RgbLinear switch {
                var rgb => new Vector4((float)rgb.R, (float)rgb.G, (float)rgb.B, 1f),
            }).ThrowIfFail());

    public static Blackbody Default { get; } = new(800d, 2000d);

    public ColorRamp Glow(Gamut gamut) => s_glow((this, gamut));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RampTables {
    public const int Samples = 257;

    public static Fin<ColorRamp> Of(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Endpoint, Samples, working);

    public static Fin<ColorRamp> Integral(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Midpoint, 4096, working);

    public static Fin<ColorRamp> Levels(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Endpoint, 4096, working);

    private static Fin<ColorRamp> Sampled(Seq<RampStop> ramp, RampSampling sampling, int samples, Gamut working)
        => RampStop.Across(ramp, working).Match(Some: light => ColorRamp.Sampled(sampling, samples, light), None: () => ColorRamp.From(sampling, []));

    public static ImmutableArray<Vector4> Lights(Seq<Unicolour> colors, Gamut working) => [.. colors.Map(working.Linear)];

    public static SignalLight Light(Unicolour color, PassContext context) => new(context.Working.Linear(color), context.Signal.Encode);

    public static Fin<PixelPass> Table(ImmutableArray<Vector4> lights, PassContext context)
        => PixelPass.Table(lights.AsSpan()).Map(straight => new PixelPass.Point(straight.Opaque, context.Signal.Encode).WithAlpha(straight));

    public static Fin<PixelPass> Associated(ImmutableArray<Vector4> lights, PassContext context)
        => PixelFrame.Row(lights.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(context.Working, new Transfer.Linear()))).Map(PixelPass (row) => new PixelPass.Point(PixelPass.Of(row), context.Signal.Encode));
}

internal static class Presets {
    public static Seq<RampStop> White { get; } = [new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 0f)];

    public static float Map(float value, (float Low, float High) edges) => float.Clamp((value - edges.Low) / (edges.High - edges.Low), 0f, 1f);

    public static Seq<RampStop> Sampled(Func<float, Vector4> light, params ReadOnlySpan<float> positions) => [.. positions.ToArray().Select(position => RampStop.Of(light(position), Gamut.StandardRgb, position))];

    public static Seq<RampStop> Solid(Vector3 light) => [RampStop.Of(new(light, 1f), Gamut.StandardRgb, 0f)];
}
