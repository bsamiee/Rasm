using System.ComponentModel;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Video;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PixelSort(
    [property: Description("Measure that bounds each run and orders its pixels")] SortMetric Key,
    [property: Description("Lowest metric a sorted run holds")] float Low,
    [property: Description("Highest metric a sorted run holds")] float High,
    SortDirection Direction) : IEffect<PixelSort> {
    public static PixelSort Default { get; } = new(SortMetric.Luma, 0f, 0.3f, SortDirection.Right);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Some(Direction.Sorted(input, Key, context.Formed ? GradingStyle.Video : GradingStyle.Linear, context.Working, Low, High));
}
