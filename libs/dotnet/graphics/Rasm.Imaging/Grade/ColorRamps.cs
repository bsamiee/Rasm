using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RampSampling {
    public static readonly RampSampling Endpoint = new(0f);
    public static readonly RampSampling Midpoint = new(0.5f);

    public float Offset { get; }

    public Fin<Seq<float>> Positions(int count)
        => from row in PixelExtent.Validated(count, 1)
           let span = row.Width - 1 + 2d * Offset
           from _ in Fault.Unless(span > 0d, ImagingReason.Range, count)
           select toSeq(Generate.LinearSpacedMap(row.Width, Offset / span, 1d - Offset / span, static position => (float)position));
}

public sealed class ColorRamp {
    private ColorRamp(RampSampling sampling, ImmutableArray<Vector4> samples) => (Sampling, Samples) = (sampling, samples);

    public RampSampling Sampling { get; }
    public ImmutableArray<Vector4> Samples { get; }

    public static Fin<ColorRamp> From(RampSampling sampling, ImmutableArray<Vector4> samples)
        => Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.NoSamples, samples.AsSpan().Length).Map(_ => new ColorRamp(sampling, samples));

    public static Fin<ColorRamp> Sampled(RampSampling sampling, int count, Func<float, Vector4> sample)
        => sampling.Positions(count).Map(positions => new ColorRamp(sampling, [.. positions.Map(sample)]));

    public static Fin<ColorRamp> Of(Seq<RampStop> stops, Gamut gamut, RampSampling sampling, int count)
        => RampStop.Across(stops, gamut).ToFin(Fault.Of(ImagingReason.NoSamples, stops.Count)).Bind(light => Sampled(sampling, count, light));

    public static Fin<ColorRamp> Of(Colourmap colors, Gamut gamut, RampSampling sampling, int count) => Sampled(sampling, count, position => gamut.Linear(colors.Map(position)));

    public static Fin<ColorRamp> Glow(UnitsNet.Temperature cool, UnitsNet.Temperature hot, Gamut gamut, RampSampling sampling, int count)
        => Sampled(sampling, count, position => gamut.Linear(new Wacton.Unicolour.Temperature(double.Lerp((double)cool.Kelvins, (double)hot.Kelvins, position)).Emission(gamut)));
}

public sealed record RampStop(Unicolour Color, float Position) {
    private static readonly Polynomial s_ease = new(0d, 0d, 3d, -2d);

    public bool Eased { get; init; }

    public static RampStop Of(Vector4 light, Gamut gamut, float position) => new(new Unicolour(gamut.Configuration, ColourSpace.RgbLinear, light.X, light.Y, light.Z, light.W), position);

    public static Seq<RampStop> Grayscale { get; } = [new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), 0f), new(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), 1f)];

    public static Seq<RampStop> Threshold(Vector3 light, Gamut gamut, float low, float high, bool eased = false)
        => [Of(new(light, 0f), gamut, low), Of(new(light, 1f), gamut, high) with { Eased = eased }];

    public static Option<Func<float, Vector4>> Across(Seq<RampStop> ramp, Gamut gamut) {
        (float Position, bool Eased, Vector4 Light)[] stops = [.. ramp.OrderBy(static stop => stop.Position).Select(stop => (stop.Position, stop.Eased, gamut.Linear(stop.Color)))];
        float[] edges = [.. stops.Select(static stop => stop.Position), float.PositiveInfinity];
        return Some<Func<float, Vector4>>(position => {
            int next = edges.AsSpan().IndexOfAnyExceptInRange(float.NegativeInfinity, position);
            return (Low: stops[int.Max(next - 1, 0)], High: stops[int.Min(next, stops.Length - 1)]) switch {
                var (low, high) when high.Position > low.Position => Mixed(low.Light, high.Light, (position - low.Position) / (high.Position - low.Position), high.Eased),
                var (low, _) => low.Light,
            };
        }).Filter(_ => stops.Length > 0);
    }

    private static Vector4 Mixed(Vector4 low, Vector4 high, float fraction, bool eased) {
        float progress = eased ? (float)s_ease.Evaluate(fraction) : fraction;
        return float.Lerp(low.W, high.W, progress) switch {
            0f => low,
            var alpha => new(Vector3.Lerp(low.AsVector3(), high.AsVector3(), high.W * progress / alpha), alpha),
        };
    }
}
