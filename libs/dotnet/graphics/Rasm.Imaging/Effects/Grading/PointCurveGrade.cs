using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PointCurveGrade(GradingRgbCurve Curves, [property: Range(0f, 1f)] float PreserveHue = 0f) : IEffect<PointCurveGrade> {
    public static PointCurveGrade Default { get; } = new(GradingRgbCurve.Neutral(GradingStyle.Linear));

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Curves.Graded(GradingStyle.Linear, PreserveHue).Map(PixelPass (graded) => new PixelPass.Point(input, graded));
}
