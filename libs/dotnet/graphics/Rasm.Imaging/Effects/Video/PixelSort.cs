using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PixelSort(
    [property: Description("Measure that bounds each run and orders its pixels")] SortMetric Key,
    [property: Description("Lowest metric a sorted run holds")] float Low,
    [property: Description("Highest metric a sorted run holds")] float High) : IEffect<PixelSort>, IDomains<PixelSort> {
    public static Seq<DomainRule<PixelSort>> Domains { get; } = [
        DomainRule.Of(static (PixelSort state) => state.High, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PixelSort Default { get; } = new(SortMetric.Luma, 0f, 0.3f);

    [Description("Direction the lines run and their pixels ascend in, 0 to the right and a quarter turn down")]
    public Angle Heading { get; init; }

    [Description("Length after which a run ends and the next begins")]
    public Option<ShortSideLength> Length { get; init; }

    [Description("Share of that length by which the ends of runs stray")]
    [Range(0f, 1f)] public float Raggedness { get; init; }

    [Description("Share of the way each pixel goes to its sorted place")]
    [Range(0f, 1f)] public float Share { get; init; } = 1f;

    [Description("Maximum random shift of the sort thresholds on each row, in the selected key's units")]
    public float Jitter { get; init; }

    public int Seed { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Fault.Unless(Jitter is >= 0f and < float.PositiveInfinity && Raggedness is >= 0f and <= 1f && Share is >= 0f and <= 1f, ImagingReason.Range, (Jitter, Raggedness, Share))
            .Map(_ => Some<EffectResult>(new PixelPass.Sorted(input, new SortOrder.Spans(Key, context.Signal is Transfer.Linear ? GradingStyle.Linear : GradingStyle.Video, context.Working, Low, High) {
                Heading = Heading, Jitter = Jitter, Length = Length.Map(length => int.Max(2, (int)double.Round(length.Pixels(context.Extent), MidpointRounding.ToEven))).IfNone(0),
                Raggedness = Raggedness, Share = Share, Seed = Seed,
            })));
}
