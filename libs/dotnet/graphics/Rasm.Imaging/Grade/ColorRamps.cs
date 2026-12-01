using System.Numerics;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RampSampling {
    public static readonly RampSampling Endpoint = new(0f);
    public static readonly RampSampling Midpoint = new(0.5f);

    public float Offset { get; }

    public Fin<Seq<float>> Positions(int count) =>
        (count - 1 + (2f * Offset)) switch {
            var span => Fault.Unless(span > 0f && count < System.Array.MaxLength, ImagingReason.Range, count).Map(_ => toSeq(Enumerable.Range(0, count)).Map(at => (at + Offset) / span)),
        };
}

public sealed class ColorRamp {
    private ColorRamp(RampSampling sampling, ImmutableArray<Vector4> samples) => (Sampling, Samples) = (sampling, samples);

    public RampSampling Sampling { get; }
    public ImmutableArray<Vector4> Samples { get; }

    public static Fin<ColorRamp> From(RampSampling sampling, ImmutableArray<Vector4> samples) =>
        Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.Empty, samples).Map(_ => new ColorRamp(sampling, samples));

    public static Fin<ColorRamp> Sampled(RampSampling sampling, int count, Func<float, Vector4> sample) =>
        sampling.Positions(count).Map(positions => new ColorRamp(sampling, [.. positions.Map(sample)]));
}
