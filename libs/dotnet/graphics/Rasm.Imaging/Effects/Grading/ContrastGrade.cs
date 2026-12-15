using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ContrastGrade(
    [property: Range(0.01f, 4f)] float Amount = 1f,
    [property: Description("Stops from middle gray where contrast turns"), Range(-7f, 7f)] float Pivot = 0f,
    [property: Range(-1f, 1f)] float Vibrance = 0f,
    [property: Range(0f, 4f)] float Saturation = 1f) : IEffect<ContrastGrade> {
    public static ContrastGrade Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (GradingPrimary.Neutral(GradingStyle.Linear) with {
            Contrast = new GradingRgbm(1f, 1f, 1f, Amount),
            Pivot = Pivot,
            Vibrance = Vibrance,
            Saturation = Saturation,
        }).Graded(GradingStyle.Linear, context.Working).Map(PixelPass (graded) => new PixelPass.Point(input, graded));
}
