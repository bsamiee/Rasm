using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Deband(
    [property: Range(0f, 1f)] float Threshold = 2f / byte.MaxValue,
    [property: Range(0f, 4f)] float Dither = 1f) : IEffect<Deband>, IDomains<Deband> {
    public static Deband Default { get; } = new();

    public static Seq<DomainRule<Deband>> Domains { get; } = [
        DomainRule.Of(static (Deband state) => state.Threshold, static _ => Scale.Percent with { Usual = Some((0d, 0.04d)) }),
        DomainRule.Of(static (Deband state) => state.Dither, static _ => Scale.Percent.Within(0d, 4d)),
    ];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    bool IEffect<Deband>.Idle => (float)Radius is 0f && Dither is 0f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(Threshold is >= 0f and <= 1f && Dither is >= 0f and <= 4f, ImagingReason.Range, (Threshold, Dither))
           let radius = (float)double.Min(Radius.Pixels(context.Canvas), int.Max(context.Extent.Width, context.Extent.Height))
           select Some(context.Replacement(new Finishing.Debanding(input, radius, Threshold, Dither)));
}
