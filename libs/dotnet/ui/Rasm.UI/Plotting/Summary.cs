using System.Numerics.Tensors;
using MathNet.Numerics.Statistics;
using Rasm.UI.Mounting;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Summary : IInterpolated<Summary> {
    public float Minimum { get; }
    public float Lower { get; }
    public float Median { get; }
    public float Upper { get; }
    public float Maximum { get; }

    public static Fin<Summary> Validated(float minimum, float firstQuartile, float median, float thirdQuartile, float maximum)
        => Fault.Unless(float.IsFinite(minimum) && float.IsFinite(maximum) && minimum <= firstQuartile && firstQuartile <= median && median <= thirdQuartile && thirdQuartile <= maximum, UIReason.Order, (minimum, firstQuartile, median, thirdQuartile, maximum))
            .Map(_ => new Summary(minimum, firstQuartile, median, thirdQuartile, maximum));

    public static Fin<Summary> Of(Samples samples) => Summarized(samples.Finite);

    private static Fin<Summary> Summarized(double[] finite) => Fault.Unless(finite.Length > 0, UIReason.Missing, finite.Length).Map(_ => Five(ArrayStatistics.FiveNumberSummaryInplace(finite)));

    private static Summary Five(double[] five) => new((float)five[0], (float)five[1], (float)five[2], (float)five[3], (float)five[4]);

    public Option<Summary> Toward(Summary to, float progress)
        => Validated(float.Lerp(Minimum, to.Minimum, progress), float.Lerp(Lower, to.Lower, progress), float.Lerp(Median, to.Median, progress), float.Lerp(Upper, to.Upper, progress), float.Lerp(Maximum, to.Maximum, progress)).ToOption();

    public float Distance(Summary to)
        => TensorPrimitives.Distance([Minimum, Lower, Median, Upper, Maximum], [to.Minimum, to.Lower, to.Median, to.Upper, to.Maximum]);
}
