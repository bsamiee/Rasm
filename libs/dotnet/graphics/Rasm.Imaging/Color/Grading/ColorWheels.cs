using System.Linq.Expressions;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorWheels(GradingWheels Wheels) : IEffect<ColorWheels>, IDomains<ColorWheels> {
    public static ColorWheels Default { get; } = new(new GradingWheels(GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Unit, 0.333f, 0.55f, 0.45f));

    public static Seq<DomainRule<ColorWheels>> Domains { get; } = [
        .. Seq<Expression<Func<ColorWheels, GradingRgbm>>>(
                static state => state.Wheels.Global, static state => state.Wheels.Shadows, static state => state.Wheels.Midtones, static state => state.Wheels.Highlights)
            .Bind(static wheel => DomainRule.Each(
                wheel, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0.5d, 1.5d)) },
                static channel => channel.Red, static channel => channel.Green, static channel => channel.Blue, static channel => channel.Master)),
        .. Seq<Expression<Func<ColorWheels, float>>>(
                static state => state.Wheels.ShadowsEnd, static state => state.Wheels.HighlightsStart, static state => state.Wheels.HighlightsWidth)
            .Map(static zone => DomainRule.Of(zone, static _ => Scale.Percent)),
        .. DomainRule.Each(static (ColorWheels state) => state.Wheels, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0d, 2d)) },
            static wheels => wheels.ShadowSaturation, static wheels => wheels.MidtoneSaturation, static wheels => wheels.HighlightSaturation),
    ];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Wheels.Graded(context.Working));
}
