using System.Linq.Expressions;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ToneZones(GradingTone Zones) : IEffect<ToneZones>, IDomains<ToneZones> {
    public static ToneZones Default { get; } = new(GradingTone.Neutral(GradingStyle.Linear));

    public static Seq<DomainRule<ToneZones>> Domains { get; } = [
        .. Seq<Expression<Func<ToneZones, GradingRgbmsw>>>(
                state => state.Zones.Blacks, state => state.Zones.Shadows, state => state.Zones.Midtones, state => state.Zones.Highlights, state => state.Zones.Whites)
            .Bind(static zone =>
                DomainRule.Each(zone, static _ => Scale.Free.Within(0.01d, 1.99d), channel => channel.Red, channel => channel.Green, channel => channel.Blue, channel => channel.Master)
                + DomainRule.Each(zone, static _ => Scale.Free.Within(-10d, 10d), channel => channel.Start, channel => channel.Width)),
        DomainRule.Of((ToneZones state) => state.Zones.SContrast, static _ => Scale.Free.Within(0.01d, 1.99d)),
    ];

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => input.Transformed(Zones.Graded(GradingStyle.Linear));
}
