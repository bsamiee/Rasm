using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SelectiveColor(
    HueRange Range,
    UnitsNet.Angle Shift = default,
    [property: Range(0f, 4f)] float Saturation = 1f,
    [property: Description("Stops of light inside the range")][property: Range(-4f, 4f)] float Exposure = 0f) : IEffect<SelectiveColor>, IDomains<SelectiveColor> {
    public static SelectiveColor Default { get; } = new(HueRange.Open);

    public static Seq<DomainRule<SelectiveColor>> Domains { get; } =
        [DomainRule.Of(static (SelectiveColor state) => state.Saturation, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0d, 2d)) }),
         DomainRule.Of(static (SelectiveColor state) => state.Shift, static _ => Scale.Angle.Within(-double.Pi, double.Pi) with { Curve = new ScaleCurve.Periodic(double.Tau) })];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => EffectResult.Graded(input, Range.Graded(GradingStyle.Linear, context.Working, (float)Shift.Revolutions, Saturation, Exposure));

    public Option<Func<Vector3, Fin<SelectiveColor>>> AroundHue()
        => Some<Func<Vector3, Fin<SelectiveColor>>>(light => Range.Around(light).Map(range => this with { Range = range }));
}

public sealed record HueIsolation(HueRange Range) : IEffect<HueIsolation> {
    public static HueIsolation Default { get; } = new(HueRange.Open);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Range.Isolated(GradingStyle.Linear, context.Working));

    public Option<Func<Vector3, Fin<HueIsolation>>> AroundHue()
        => Some<Func<Vector3, Fin<HueIsolation>>>(light => Range.Around(light).Map(range => this with { Range = range }));
}
