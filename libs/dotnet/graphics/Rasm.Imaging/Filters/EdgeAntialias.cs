using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeAntialias(
    [property: Range(0f, 1f)] float Threshold = 0.06f,
    [property: Range(1, byte.MaxValue)] int Search = 12) : IEffect<EdgeAntialias>, IDomains<EdgeAntialias> {
    public static EdgeAntialias Default { get; } = new();

    public static Seq<DomainRule<EdgeAntialias>> Domains { get; } = [DomainRule.Of(static (EdgeAntialias state) => state.Threshold, static _ => Scale.Percent)];

    [Description("What antialiasing leaves alone")]
    public Option<Coverage> Protection { get; init; }

    bool IEffect<EdgeAntialias>.Idle => Protection == Some(Coverage.Whole);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(Threshold is >= 0f and <= 1f && Search is >= 1 and <= byte.MaxValue, ImagingReason.Range, (Threshold, Search))
           from protection in Protection.Traverse(coverage => coverage.Plane(input, context)).As()
           select Some(context.Replacement(new Finishing.Antialiasing(input, protection.Flatten(), context.Working.Luminance, context.Signal is not Transfer.Linear, Threshold, Search)));
}
