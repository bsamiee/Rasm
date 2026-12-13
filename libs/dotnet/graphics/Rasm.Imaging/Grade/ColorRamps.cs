using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RampSampling {
    public static readonly RampSampling Endpoint = new(0f);
    public static readonly RampSampling Midpoint = new(0.5f);

    public float Offset { get; }

    public Fin<Seq<float>> Positions(int count)
        => from row in PixelExtent.Validated(count, 1)
           let span = row.Width - 1 + (2d * Offset)
           from _ in Fault.Unless(span > 0d, ImagingReason.Range, count)
           select toSeq(Generate.LinearSpacedMap(row.Width, Offset / span, 1d - (Offset / span), static position => (float)position));
}

public sealed class ColorRamp {
    private ColorRamp(RampSampling sampling, ImmutableArray<Vector4> samples) => (Sampling, Samples) = (sampling, samples);

    public RampSampling Sampling { get; }
    public ImmutableArray<Vector4> Samples { get; }

    public static Fin<ColorRamp> From(RampSampling sampling, ImmutableArray<Vector4> samples)
        => Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.NoSamples, samples.AsSpan().Length).Map(_ => new ColorRamp(sampling, samples));

    public static Fin<ColorRamp> Sampled(RampSampling sampling, int count, Func<float, Vector4> sample)
        => sampling.Positions(count).Map(positions => new ColorRamp(sampling, [.. positions.Map(sample)]));
}
