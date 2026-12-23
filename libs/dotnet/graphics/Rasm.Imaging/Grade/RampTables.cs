using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Editing.Values;

namespace Rasm.Imaging.Grade;

// --- [TYPES] ---------------------------------------------------------------------------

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

public sealed class RampTable {
    public RampSampling Sampling { get; }
    public ImmutableArray<Vector4> Samples { get; }

    private RampTable(RampSampling sampling, ImmutableArray<Vector4> samples) => (Sampling, Samples) = (sampling, samples);

    public static Fin<RampTable> From(RampSampling sampling, ImmutableArray<Vector4> samples)
        => Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.NoSamples, samples.AsSpan().Length).Map(_ => new RampTable(sampling, samples));

    public static Fin<RampTable> Sampled(RampSampling sampling, int count, Func<float, Vector4> sample)
        => sampling.Positions(count).Map(positions => new RampTable(sampling, [.. positions.Map(sample)]));

    public static Fin<RampTable> Of(ColorRamp ramp, Gamut gamut, RampSampling sampling, int count = 257)
        => from positions in sampling.Positions(count)
           from _ in Fault.Unless(!ramp.Stops.IsEmpty, ImagingReason.NoSamples, ramp)
           from colors in positions.Traverse(position => ramp.At(Fraction.Clamped(position)).Bind(static color => color.Literal)).As().ToFin(Fault.Of(ImagingReason.Unsupported, ramp))
           select new RampTable(sampling, [.. colors.Map(gamut.Linear)]);

    public static Fin<RampTable> Integral(ColorRamp ramp, Gamut gamut, int count = 4096) => Of(ramp, gamut, RampSampling.Midpoint, count);

    public static Fin<RampTable> Levels(ColorRamp ramp, Gamut gamut, int count = 4096) => Of(ramp, gamut, RampSampling.Endpoint, count);

    public static Fin<RampTable> Glow(UnitsNet.Temperature cool, UnitsNet.Temperature hot, double warm, double radiance, Gamut gamut, RampSampling sampling, int count) {
        double low = cool.Kelvins.ToDouble();
        double high = hot.Kelvins.ToDouble();
        double power = double.Log(0.5d) / double.Log(double.Clamp(warm, 1d / 256d, 255d / 256d));
        return Fault.Unless(low > 0d && high > 0d && double.IsFinite(low) && double.IsFinite(high) && double.IsFinite(warm) && double.IsFinite(radiance),
                ImagingReason.Range, (cool, hot, warm, radiance))
            .Bind(_ => Sampled(sampling, count, position => {
                double kelvins = 1d / double.Lerp(1d / low, 1d / high, double.Pow(position, power));
                Vector4 light = gamut.Linear(new Wacton.Unicolour.Temperature(kelvins).Emission(gamut));
                return light * new Vector4(new Vector3((float)double.Pow(kelvins / high, radiance)), 1f);
            }).Bind(table => Fault.Ensure(table, static held => held.Samples.All(static value => Vector4.AllWhereAllBitsSet(Vector4.IsFinite(value))), ImagingReason.Range)));
    }
}
