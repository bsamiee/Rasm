using System.Linq.Expressions;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorWheels(GradingWheels Wheels) : IEffect<ColorWheels>, IDomains<ColorWheels> {
    public static ColorWheels Default {
        get {
            GradingRgbm unit = GradingPrimary.Neutral(GradingStyle.Linear).Gain;
            return new(new GradingWheels(unit, unit, unit, unit, 0.333f, 0.55f, 0.45f));
        }
    }

    public static Seq<DomainRule<ColorWheels>> Domains { get; } = [
        .. Seq<Expression<Func<ColorWheels, GradingRgbm>>>(
                state => state.Wheels.Global, state => state.Wheels.Shadows, state => state.Wheels.Midtones, state => state.Wheels.Highlights)
            .Bind(static wheel => Seq(nameof(GradingRgbm.Red), nameof(GradingRgbm.Green), nameof(GradingRgbm.Blue), nameof(GradingRgbm.Master))
                .Map(channel => DomainRule.Of(
                    Expression.Lambda<Func<ColorWheels, float>>(Expression.Property(wheel.Body, channel), wheel.Parameters), static _ => Scale.Free.Within(0d, 4d)))),
        .. Seq<Expression<Func<ColorWheels, float>>>(state => state.Wheels.ShadowsEnd, state => state.Wheels.HighlightsStart, state => state.Wheels.HighlightsWidth)
            .Map(static zone => DomainRule.Of(zone, static _ => Scale.Percent)),
    ];

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => Wheels.Graded(context.Working).Map(PixelPass (graded) => new PixelPass.Point(input, graded));
}
