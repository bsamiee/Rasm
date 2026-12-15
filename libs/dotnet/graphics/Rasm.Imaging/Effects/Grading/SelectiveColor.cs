using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SelectiveColor(
    HueRange Range,
    Angle Shift = default,
    [property: Range(0f, 4f)] float Saturation = 1f,
    [property: Description("Stops of light inside the range"), Range(-4f, 4f)] float Exposure = 0f) : IEffect<SelectiveColor>, IDomains<SelectiveColor> {
    public static SelectiveColor Default { get; } = new(HueRange.Open);

    public static Seq<DomainRule<SelectiveColor>> Domains { get; } =
        [DomainRule.Of((SelectiveColor state) => state.Shift, static _ => Scale.Angle.Within(-double.Pi, double.Pi) with { Curve = new ScaleCurve.Periodic(double.Tau) })];

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => input.Transformed(Range.Graded(GradingStyle.Linear, context.Working, (float)Shift.Revolutions, Saturation, Exposure));
}

public sealed record HueIsolation(HueRange Range) : IEffect<HueIsolation> {
    public static HueIsolation Default { get; } = new(HueRange.Open);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => input.Transformed(Range.Isolated(GradingStyle.Linear, context.Working));
}
