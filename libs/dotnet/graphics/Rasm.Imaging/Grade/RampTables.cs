using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Values;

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

public sealed class RampTable {
    private RampTable(RampSampling sampling, ImmutableArray<Vector4> samples) => (Sampling, Samples) = (sampling, samples);

    public RampSampling Sampling { get; }
    public ImmutableArray<Vector4> Samples { get; }

    public static Fin<RampTable> From(RampSampling sampling, ImmutableArray<Vector4> samples)
        => Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.NoSamples, samples.AsSpan().Length).Map(_ => new RampTable(sampling, samples));

    public static Fin<RampTable> Sampled(RampSampling sampling, int count, Func<float, Vector4> sample)
        => sampling.Positions(count).Map(positions => new RampTable(sampling, [.. positions.Map(sample)]));

    public static Fin<RampTable> Of(ColorRamp ramp, Gamut gamut, RampSampling sampling, int count = 257)
        => sampling.Positions(count)
            .Bind(positions => positions.TraverseM(position => ramp.At(Fraction.Clamped(position)).ToFin(Fault.Of(ImagingReason.NoSamples, ramp.Stops.Count))
                .Bind(static color => color.Literal.ToFin(Fault.Of(ImagingReason.Unsupported, color)))
                .Map(gamut.Linear)).As())
            .Map(samples => new RampTable(sampling, [.. samples]));

    public static Fin<RampTable> Integral(ColorRamp ramp, Gamut gamut, int count = 4096) => Of(ramp, gamut, RampSampling.Midpoint, count);

    public static Fin<RampTable> Levels(ColorRamp ramp, Gamut gamut, int count = 4096) => Of(ramp, gamut, RampSampling.Endpoint, count);

    public static Fin<RampTable> Glow(UnitsNet.Temperature cool, UnitsNet.Temperature hot, Gamut gamut, RampSampling sampling, int count)
        => Sampled(sampling, count, position => gamut.Linear(new Wacton.Unicolour.Temperature(double.Lerp((double)cool.Kelvins, (double)hot.Kelvins, position)).Emission(gamut)));
}
