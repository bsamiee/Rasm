using System.Numerics;
using Darkroom.Chain;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RampStop(Unicolour Color, float Position) {
    private static readonly Polynomial s_even = new(0d, 1d);
    private static readonly Polynomial s_ease = new(0d, 0d, 3d, -2d);

    public bool Eased { get; init; }

    public static RampStop Of(Vector4 light, float position) => new(new Unicolour(ColourSpace.RgbLinear, light.X, light.Y, light.Z, light.W), position);

    public static Option<Func<float, Vector4>> At(Seq<RampStop> ramp, Gamut working)
        => ramp.OrderBy(static stop => stop.Position).Select(stop => (stop.Position, Ease: stop.Eased ? s_ease : s_even, Light: working.Linear(stop.Color))).ToArray() switch {
            [] => None,
            var stops => stops.Select(static stop => stop.Position).Append(float.PositiveInfinity).ToArray() switch {
                var edges => Some<Func<float, Vector4>>(position => edges.AsSpan().IndexOfAnyExceptInRange(float.NegativeInfinity, position) switch {
                    var next => (Low: stops[int.Max(next - 1, 0)], High: stops[int.Min(next, stops.Length - 1)]) switch {
                        var (low, high) when high.Position > low.Position =>
                            Mixed(low.Light, high.Light, (float)high.Ease.Evaluate((position - low.Position) / (high.Position - low.Position))),
                        var (low, _) => low.Light,
                    },
                }),
            },
        };

    private static Vector4 Mixed(Vector4 low, Vector4 high, float progress)
        => float.Lerp(low.W, high.W, progress) switch {
            0f => low,
            var alpha => new(Vector3.Lerp(low.AsVector3(), high.AsVector3(), high.W * progress / alpha), alpha),
        };
}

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
        => RampStop.At(ramp, working).Match(Some: light => ColorRamp.Sampled(sampling, samples, light), None: () => ColorRamp.From(sampling, []));

    public static ImmutableArray<Vector4> Lights(Seq<Unicolour> colors, Gamut working) => [.. colors.Map(working.Linear)];

    public static SignalLight Light(Unicolour color, PassContext context) => new(context.Working.Linear(color), context.Signal.Encode);

    public static Fin<PixelPass> Table(ImmutableArray<Vector4> lights, PassContext context)
        => PixelFrame.Row(lights.AsSpan()).Map(PixelPass (row) => new PixelPass.Data(new ImageSource.Frame(row)) switch {
            var straight => new PixelPass.Point(straight.Opaque, context.Signal.Encode).WithAlpha(straight),
        });

    public static Fin<PixelPass> Associated(ImmutableArray<Vector4> lights, PassContext context)
        => PixelFrame.Row(lights.AsSpan()).Map(PixelPass (row) => new PixelPass.Point(new PixelPass.Image(new ImageSource.Frame(row)), context.Signal.Encode));
}

internal static class Presets {
    public static Seq<RampStop> Grayscale { get; } = [new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), 0f), new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 1f)];
    public static Seq<RampStop> White { get; } = [new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 0f)];

    public static float Map(float value, (float Low, float High) edges) => float.Clamp((value - edges.Low) / (edges.High - edges.Low), 0f, 1f);

    public static Seq<RampStop> Sampled(Func<float, Vector4> light, params ReadOnlySpan<float> positions) => [.. positions.ToArray().Select(position => RampStop.Of(light(position), position))];

    public static Seq<RampStop> Threshold(Vector3 light, float low, float high, bool eased = false)
        => [RampStop.Of(new(light, 0f), low), RampStop.Of(new(light, 1f), high) with { Eased = eased }];

    public static Seq<RampStop> Solid(Vector3 light) => [RampStop.Of(new(light, 1f), 0f)];
}
