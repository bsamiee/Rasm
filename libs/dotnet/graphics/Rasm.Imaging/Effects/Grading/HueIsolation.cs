using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HueIsolation(HueRange Range) : IEffect<HueIsolation> {
    public static HueIsolation Default { get; } = new(HueRange.Open);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Range.Isolated(GradingStyle.Linear, context.Working).Map(PixelPass (isolated) => new PixelPass.Point(input, isolated));
}
