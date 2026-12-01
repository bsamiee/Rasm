using System.Numerics;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class ColorRamp {
    private ColorRamp(ImmutableArray<Vector4> samples) => Samples = samples;

    public ImmutableArray<Vector4> Samples { get; }

    public static Fin<ColorRamp> From(ImmutableArray<Vector4> samples) =>
        Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.Empty, samples).Map(_ => new ColorRamp(samples));

    public static Fin<ColorRamp> Sampled(int intervals, Func<float, Vector4> sample) =>
        Fault.Unless(intervals > 0 && intervals < System.Array.MaxLength, ImagingReason.Range, intervals)
            .Map(_ => new ColorRamp([.. Enumerable.Range(0, intervals + 1).Select(at => sample(at / (float)intervals))]));
}

public sealed class RampIntegral {
    private RampIntegral(ImmutableArray<Vector4> bins) => Bins = bins;

    public ImmutableArray<Vector4> Bins { get; }

    public static Fin<RampIntegral> From(ImmutableArray<Vector4> samples) =>
        Fault.Unless(!samples.IsDefaultOrEmpty, ImagingReason.Empty, samples).Map(_ => new RampIntegral(samples));

    public static Fin<RampIntegral> Sampled(int bins, Func<float, Vector4> sample) =>
        Fault.Unless(bins > 0 && bins < System.Array.MaxLength, ImagingReason.Range, bins)
            .Map(_ => new RampIntegral([.. Enumerable.Range(0, bins).Select(at => sample((at + 0.5f) / bins))]));
}
