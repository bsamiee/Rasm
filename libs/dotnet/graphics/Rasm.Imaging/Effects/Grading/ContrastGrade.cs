using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Color;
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
        => input.Transformed((GradingPrimary.Neutral(GradingStyle.Linear) with {
            Contrast = GradingRgbm.Unit with { Master = Amount },
            Pivot = Pivot,
            Vibrance = Vibrance,
            Saturation = Saturation,
        }).Graded(GradingStyle.Linear, context.Working));
}

public sealed record Levels(
    [property: Description("Scene light that becomes black"), Range(-1f, 1f)] float Black = 0f,
    [property: Description("Stops from black to scene light that becomes white"), Range(-8f, 8f)] float White = 0f) : IEffect<Levels> {
    public static Levels Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this == Default ? None : input.Transformed(new ColorTransform.Range(Some((Black, 0f)), Some((Black + float.Exp2(White), 1f)), Clamps: false));
}
