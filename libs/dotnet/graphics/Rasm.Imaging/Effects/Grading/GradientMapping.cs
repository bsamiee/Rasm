using Rasm.Imaging.Color;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GradientMapping(ColorRamp Ramp) : IEffect<GradientMapping> {
    public static GradientMapping Default { get; } = new(Ramps.Grayscale);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => RampTable.Of(Ramp, context.Working, RampSampling.Endpoint)
            .Map(table => Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Ramp(table, context.Working, context.Signal.Encode))));
}
