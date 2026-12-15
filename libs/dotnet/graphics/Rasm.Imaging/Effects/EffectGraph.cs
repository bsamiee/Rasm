using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectStep(Effect Effect, PixelPass Input, PixelPass Pass, PixelPass Mixed, EffectContext Context);

public sealed record EffectGraph(EffectContext Start, Seq<EffectStep> Steps, PixelPass Root, EffectContext Context) {
    public Seq<(ColorTransform Color, float Mix)> Colors
        => Steps.Choose(static step => step.Pass is PixelPass.Point point && ReferenceEquals(point.Input, step.Input) && point.Transform.Statistics.IsEmpty
            ? Some((Color: point.Transform, Mix: step.Effect.Mixed))
            : None);

    public PixelPass Colored(PixelPass input) => Colors.Fold(input, static (held, step) => held.Graded(step.Color, step.Mix));
}
