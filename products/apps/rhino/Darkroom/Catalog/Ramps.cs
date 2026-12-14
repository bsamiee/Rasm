using System.Numerics;
using System.Runtime.CompilerServices;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RampStop(Unicolour Color, float Position) {
    public bool Eased { get; init; }

    public static RampStop Of(Vector4 light, float position) => new(new Unicolour(ColourSpace.RgbLinear, light.X, light.Y, light.Z, light.W), position);
}

internal sealed record Blackbody(double Cool, double Hot) {
    private static readonly ConditionalWeakTable<Blackbody, Func<Gamut, ColorRamp>> s_glows = [];

    public static Blackbody Default { get; } = new(800d, 2000d);

    public ColorRamp Glow(Gamut gamut) => s_glows.GetValue(this, static body => memoUnsafe<Gamut, ColorRamp>(body.Emitted))(gamut);

    private ColorRamp Emitted(Gamut gamut)
        => ColorRamp.Sampled(RampSampling.Endpoint, RampTables.Samples, position => Radiance(new Wacton.Unicolour.Temperature(double.Lerp(Cool, Hot, position)).Emission(gamut).RgbLinear)).ThrowIfFail();

    private static Vector4 Radiance(RgbLinear rgb) => new((float)rgb.R, (float)rgb.G, (float)rgb.B, 1f);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RampTables {

    // --- [TABLES]

    public const int Samples = 257;

    public static Fin<ColorRamp> Of(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Endpoint, Samples, working);

    public static Fin<ColorRamp> Integral(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Midpoint, 4096, working);

    public static Fin<ColorRamp> Levels(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Endpoint, 4096, working);

    // --- [LIGHTS]

    public static ImmutableArray<Vector4> Lights(Seq<Unicolour> colors, Gamut working) => [.. colors.Map(working.Linear)];

    public static SignalLight Light(Unicolour color, PassContext context) => new(context.Working.Linear(color), context.Signal.Encode);

    public static Fin<PixelPass> Table(ImmutableArray<Vector4> lights, PassContext context)
        => PixelFrame.Row(lights.AsSpan()).Map(PixelPass (row) => new PixelPass.Data(new ImageSource.Frame(row)) switch {
            var straight => new PixelPass.Point(straight.Opaque, context.Signal.Encode).WithAlpha(straight),
        });

    public static Fin<PixelPass> Associated(ImmutableArray<Vector4> lights, PassContext context)
        => PixelFrame.Row(lights.AsSpan()).Map(PixelPass (row) => new PixelPass.Point(new PixelPass.Image(new ImageSource.Frame(row)), context.Signal.Encode));

    // --- [INTERPOLATION]

    private static Fin<ColorRamp> Sampled(Seq<RampStop> ramp, RampSampling sampling, int samples, Gamut working)
        => ramp.IsEmpty
            ? ColorRamp.From(sampling, [])
            : ColorRamp.Sampled(sampling, samples, new Interpolation([.. ramp.OrderBy(static stop => stop.Position).Select(stop => LightStop.Of(stop, working))]).At);

    private sealed class Interpolation(ImmutableArray<LightStop> stops) {
        public Vector4 At(float position) => Between(~stops.AsSpan().BinarySearch(new Past(position)), position);

        private Vector4 Between(int next, float position) => Mixed(stops[int.Max(next - 1, 0)], stops[int.Min(next, stops.Length - 1)], position);

        private static Vector4 Mixed(LightStop low, LightStop high, float position)
            => high.Position > low.Position ? Mixed(low.Light, high.Light, high.Progress((position - low.Position) / (high.Position - low.Position))) : low.Light;

        private static Vector4 Mixed(Vector4 low, Vector4 high, float progress)
            => float.Lerp(low.W, high.W, progress) switch {
                0f => low,
                var alpha => new(Vector3.Lerp(low.AsVector3(), high.AsVector3(), high.W * progress / alpha), alpha),
            };
    }

    private readonly record struct LightStop(Vector4 Light, float Position, bool Eased) {
        public static LightStop Of(RampStop stop, Gamut working) => new(Covered(working.Linear(stop.Color)), stop.Position, stop.Eased);

        public float Progress(float share) => Eased ? share * share * (3f - (2f * share)) : share;

        private static Vector4 Covered(Vector4 light) => light with { W = float.Clamp(light.W, 0f, 1f) };
    }

    private readonly struct Past(float position) : IComparable<LightStop> {
        public int CompareTo(LightStop other) => position < other.Position ? -1 : 1;
    }
}

internal static class Presets {
    public static Seq<RampStop> Grayscale { get; } = [new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), 0f), new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 1f)];
    public static Seq<RampStop> White { get; } = [new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 0f)];

    public static float Map(float value, (float Low, float High) edges) => float.Clamp((value - edges.Low) / (edges.High - edges.Low), 0f, 1f);

    public static Seq<RampStop> Sampled(Func<float, Vector4> light, params ReadOnlySpan<float> positions)
        => [.. positions.ToArray().Select(position => RampStop.Of(light(position), position))];

    public static Seq<RampStop> Threshold(Vector3 light, float low, float high, bool eased = false)
        => [RampStop.Of(new(light, 0f), low), RampStop.Of(new(light, 1f), high) with { Eased = eased }];

    public static Seq<RampStop> Solid(Vector3 light) => [RampStop.Of(new(light, 1f), 0f)];
}
