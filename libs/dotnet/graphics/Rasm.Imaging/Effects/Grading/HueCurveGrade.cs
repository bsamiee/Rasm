using System.ComponentModel.DataAnnotations;
using MathNet.Numerics;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HueCurveGrade(GradingHueCurve Curves) : IEffect<HueCurveGrade> {
    public static HueCurveGrade Default { get; } = new(GradingHueCurve.Neutral(GradingStyle.Linear));

    public Fin<HueCurveGrade> Pinned(HueCurveKind curve, HueRange around)
        => from pins in Seq(-0.5f, 0f, 0.5f).Traverse(side => Fraction.Validated(Euclid.Modulus(around.Center.X + side * around.Width.X, 1f))).As()
           let tone = Curves.Curves[curve]
           from knots in ToneCurve.Validated(toSeq((tone.Knots + pins.Map(at => new UnitPoint(at, tone.At(at)))).DistinctBy(static knot => knot.X).OrderBy(static knot => knot.X)))
           select this with { Curves = GradingHueCurve.Create(Curves.Curves.SetItem(curve, knots), Curves.Frames) };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => input.Transformed(Curves.Graded(GradingStyle.Linear, context.Working));
}

public sealed record PointCurveGrade(GradingRgbCurve Curves, [property: Range(0f, 1f)] float PreserveHue = 0f) : IEffect<PointCurveGrade> {
    public static PointCurveGrade Default { get; } = new(GradingRgbCurve.Neutral(GradingStyle.Linear));

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => input.Transformed(Curves.Graded(GradingStyle.Linear, PreserveHue));
}
