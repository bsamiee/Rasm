using System.Linq.Expressions;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ToneZones(GradingTone Zones) : IEffect<ToneZones>, IDomains<ToneZones> {
    public static ToneZones Default { get; } = new(GradingTone.Neutral(GradingStyle.Linear));

    public static Seq<DomainRule<ToneZones>> Domains { get; } = [
        .. Seq<Expression<Func<ToneZones, GradingRgbmsw>>>(
                static state => state.Zones.Blacks, static state => state.Zones.Shadows, static state => state.Zones.Midtones,
                static state => state.Zones.Highlights, static state => state.Zones.Whites)
            .Bind(static zone =>
                DomainRule.Each(zone, static _ => Scale.Free.Within(0.01d, 1.99d),
                    static channel => channel.Red, static channel => channel.Green, static channel => channel.Blue, static channel => channel.Master)
                + DomainRule.Each(zone, static _ => Scale.Free.Within(-10d, 10d), static channel => channel.Start, static channel => channel.Width)),
        DomainRule.Of(static (ToneZones state) => state.Zones.SContrast, static _ => Scale.Free.Within(0.01d, 1.99d) with { Usual = Some((0.5d, 1.5d)) }),
    ];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Zones.Graded(GradingStyle.Linear));
}
