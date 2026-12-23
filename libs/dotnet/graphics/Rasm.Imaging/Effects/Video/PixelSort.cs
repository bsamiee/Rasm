using System.ComponentModel;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PixelSort(
    [property: Description("Measure that bounds each run and orders its pixels")] SortMetric Key,
    [property: Description("Lowest metric a sorted run holds")] float Low,
    [property: Description("Highest metric a sorted run holds")] float High,
    SortDirection Direction) : IEffect<PixelSort>, IDomains<PixelSort> {
    public static Seq<DomainRule<PixelSort>> Domains { get; } = [
        DomainRule.Of(static (PixelSort state) => state.High, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PixelSort Default { get; } = new(SortMetric.Luma, 0f, 0.3f, SortDirection.Right);

    [Description("Maximum random shift of the sort thresholds on each row, in the selected key's units")]
    public float Jitter { get; init; }

    public int Seed { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Fault.Unless(Jitter is >= 0f and < float.PositiveInfinity, ImagingReason.Range, Jitter)
            .Map(_ => Some<EffectResult>(Direction.Sorted(input, Key, context.Signal is Transfer.Linear ? GradingStyle.Linear : GradingStyle.Video, context.Working, Low, High, Jitter, Seed)));
}
