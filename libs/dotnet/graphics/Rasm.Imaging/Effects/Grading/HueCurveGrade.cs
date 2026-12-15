using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HueCurveGrade(GradingHueCurve Curves) : IEffect<HueCurveGrade> {
    public static HueCurveGrade Default { get; } = new(GradingHueCurve.Neutral(GradingStyle.Linear));

    public Fin<HueCurveGrade> Pinned(HueCurveKind curve, HueRange around)
        => (from tone in Curves.Curves.Find(curve).ToFin(Fault.Of(ImagingReason.Missing, curve))
            from pins in Seq(around.Center.X - around.Width.X / 2f, around.Center.X, around.Center.X + around.Width.X / 2f)
                .Traverse(static hue => Fraction.Validated(hue - float.Floor(hue))).As()
            from knots in ToneCurve.Validated(toSeq((tone.Knots + pins.Map(at => new UnitPoint(at, tone.At(at)))).DistinctBy(static knot => knot.X).OrderBy(static knot => knot.X)))
            select Curves.Curves.SetItem(curve, knots))
            .Bind(Fin<GradingHueCurve> (curves) => GradingHueCurve.TryCreate(curves, Curves.Frames, out GradingHueCurve? pinned, out Fault<ImagingReason>? fault) ? pinned : fault)
            .Map(pinned => this with { Curves = pinned });

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Curves.Graded(GradingStyle.Linear, context.Working).Map(PixelPass (curves) => new PixelPass.Point(input, curves));
}
