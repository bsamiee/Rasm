using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using MathNet.Numerics.Interpolation;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RampStop(Unicolour Color, float Position) {
    private static readonly CubicSpline Ease = CubicSpline.InterpolateHermiteSorted([0d, 1d], [0d, 1d], [0d, 0d]);

    public bool Eased { get; init; }

    public static Option<Unicolour> At(Seq<RampStop> ramp, float position) =>
        from low in ramp.Filter(stop => stop.Position <= position).Last | ramp.Head
        from high in ramp.Find(stop => stop.Position >= position) | ramp.Last
        select high.Position > low.Position
            ? ((position - low.Position) / (high.Position - low.Position)) switch {
                var progress => low.Color.Mix(high.Color, ColourSpace.RgbLinear, high.Eased ? Ease.Interpolate(progress) : progress),
            }
            : low.Color;
}

internal sealed record Blackbody(double Cool, double Hot) {
    public static Blackbody Default { get; } = new(800d, 2000d);

    public ColorRamp Glow(Gamut gamut) =>
        ColorRamp.Sampled(RampSampling.Endpoint, RampLight.Samples, position => new Wacton.Unicolour.Temperature(double.Lerp(Cool, Hot, position)).Emission(gamut).RgbLinear switch {
            var rgb => new Vector4((float)rgb.R, (float)rgb.G, (float)rgb.B, 1f),
        }).ThrowIfFail();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RampLight {
    public const int Samples = 257;

    public static Fin<ColorRamp> Of(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Endpoint, Samples, working);

    public static Fin<ColorRamp> Integral(Seq<RampStop> ramp, Gamut working) => Sampled(ramp, RampSampling.Midpoint, 4096, working);

    public static ImmutableArray<Vector4> Lights(Seq<Unicolour> colors, Gamut working) =>
        [.. colors.Map(color => color.ConvertToConfiguration(working.Configuration) switch {
            var held => new Vector4((float)held.RgbLinear.R, (float)held.RgbLinear.G, (float)held.RgbLinear.B, (float)held.Alpha.A),
        })];

    public static SignalLight Light(Unicolour color, PassContext context) => new(Lights([color], context.Working)[0], context.Signal.Encode);

    public static Fin<PixelPass> Table(ImmutableArray<Vector4> lights, PassContext context) =>
        Texels(lights).Map(PixelPass (texels) => new PixelPass.Data(texels) switch {
            var straight => new PixelPass.Positional(
                new PixelPass.Point(straight.Opaque, context.Signal.Encode),
                new PositionalOperation.Channels(straight, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha)),
        });

    public static Fin<PixelPass> Associated(ImmutableArray<Vector4> lights, PassContext context) =>
        Texels(lights).Map(PixelPass (texels) => new PixelPass.Point(new PixelPass.Image(texels), context.Signal.Encode));

    private static Fin<ImageSource> Texels(ImmutableArray<Vector4> lights) =>
        PixelExtent.Validated(lights.Length, 1).Map(ImageSource (extent) =>
            new ImageSource.Frame(new PixelFrame(default, extent, extent, block => MemoryMarshal.Cast<Vector4, float>(lights.AsSpan()).CopyTo(block))));

    private static Fin<ColorRamp> Sampled(Seq<RampStop> ramp, RampSampling sampling, int samples, Gamut working) =>
        sampling.Positions(samples).Bind(positions => ColorRamp.From(sampling, Lights(positions.Choose(position => RampStop.At(ramp, position)), working)));
}

internal static class Presets {
    public static Seq<RampStop> Grayscale { get; } = [new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), 0f), new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 1f)];
    public static Seq<RampStop> White { get; } = [new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 0f)];

    public static float Map(float value, (float Low, float High) edges) => float.Clamp((value - edges.Low) / (edges.High - edges.Low), 0f, 1f);

    public static Seq<RampStop> Sampled(Func<float, Vector4> light, params ReadOnlySpan<float> positions) =>
        [.. toSeq(positions.ToArray()).Map(position => light(position) switch { var held => new RampStop(new Unicolour(ColourSpace.RgbLinear, held.X, held.Y, held.Z, held.W), position) })];

    public static Seq<RampStop> Threshold(Vector3 light, float low, float high, bool eased = false) =>
        [new(new Unicolour(ColourSpace.RgbLinear, light.X, light.Y, light.Z, 0d), low), new(new Unicolour(ColourSpace.RgbLinear, light.X, light.Y, light.Z, 1d), high) { Eased = eased }];

    public static Seq<RampStop> Solid(Vector3 light) => Sampled(_ => new Vector4(light, 1f), 0f);
}
