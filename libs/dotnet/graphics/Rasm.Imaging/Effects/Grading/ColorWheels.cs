using System.Linq.Expressions;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorWheels(GradingWheels Wheels) : IEffect<ColorWheels>, IDomains<ColorWheels> {
    private static readonly GradingRgbm s_unit = new(1f, 1f, 1f, 1f);

    public static ColorWheels Default { get; } = new(new GradingWheels(s_unit, s_unit, s_unit, s_unit, 0.333f, 0.55f, 0.45f));

    public static Seq<DomainRule<ColorWheels>> Domains { get; } = [
        .. Seq<Expression<Func<ColorWheels, GradingRgbm>>>(
                state => state.Wheels.Global, state => state.Wheels.Shadows, state => state.Wheels.Midtones, state => state.Wheels.Highlights)
            .Bind(static wheel => Seq(nameof(GradingRgbm.Red), nameof(GradingRgbm.Green), nameof(GradingRgbm.Blue), nameof(GradingRgbm.Master))
                .Map(channel => DomainRule.Of(
                    Expression.Lambda<Func<ColorWheels, float>>(Expression.Property(wheel.Body, channel), wheel.Parameters), static _ => Scale.Free.Within(0d, 4d)))),
        DomainRule.Of((ColorWheels state) => state.Wheels.ShadowsEnd, static _ => Scale.Percent),
        DomainRule.Of((ColorWheels state) => state.Wheels.HighlightsStart, static _ => Scale.Percent),
        DomainRule.Of((ColorWheels state) => state.Wheels.HighlightsWidth, static _ => Scale.Percent),
    ];

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => Wheels.Graded(context.Working).Map(PixelPass (graded) => new PixelPass.Point(input, graded));
}
