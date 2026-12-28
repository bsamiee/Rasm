using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HueCurveGrade(GradingHueCurve Curves) : IEffect<HueCurveGrade> {
    public static HueCurveGrade Default { get; } = new(GradingHueCurve.Neutral(GradingStyle.Linear));

    public Fin<HueCurveGrade> Pinned(HueCurveKind curve, HueRange around)
        => from pins in Seq(-0.5f, 0f, 0.5f).Traverse(side => Fraction.Validated(Euclid.Modulus(around.Center.X + side * around.Width.X, 1f))).As()
           let tone = Curves.Curves[curve]
           let added = pins.Distinct().Filter(at => !tone.Knots.Exists(knot => knot.X == at)).Map(at => new UnitPoint(at, tone.At(at)))
           from knots in tone.With(toSeq((tone.Knots + added).OrderBy(static knot => knot.X)))
           select this with { Curves = Curves.Reshaped(curve, knots) };

    public Option<Func<Vector3, Fin<HueCurveGrade>>> AroundHue()
        => Some<Func<Vector3, Fin<HueCurveGrade>>>(light => HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero).Around(light)
            .Bind(around => toSeq(HueCurveKind.Items).Filter(static kind => kind.Periodic).FoldM(this, (state, curve) => state.Pinned(curve, around)).As()));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Curves.Graded(GradingStyle.Linear, context.Working));
}

public sealed record PointCurveGrade(GradingRgbCurve Curves, [property: Range(0f, 1f)] float PreserveHue = 0f) : IEffect<PointCurveGrade> {
    public static PointCurveGrade Default { get; } = new(GradingRgbCurve.Neutral(GradingStyle.Linear));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Curves.Graded(GradingStyle.Linear, PreserveHue));
}
