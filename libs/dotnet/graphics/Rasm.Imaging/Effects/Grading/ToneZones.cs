using System.Linq.Expressions;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ToneZones(GradingTone Zones) : IEffect<ToneZones>, IDomains<ToneZones> {
    public static ToneZones Default { get; } = new(GradingTone.Neutral(GradingStyle.Linear));

    public static Seq<DomainRule<ToneZones>> Domains { get; } =
        Seq(
                (Members: Zoned(nameof(GradingRgbmsw.Red), nameof(GradingRgbmsw.Green), nameof(GradingRgbmsw.Blue), nameof(GradingRgbmsw.Master)).Add(state => state.Zones.SContrast),
                    Limit: Scale.Free.Within(0.01d, 1.99d)),
                (Members: Zoned(nameof(GradingRgbmsw.Start), nameof(GradingRgbmsw.Width)), Limit: Scale.Free.Within(-10d, 10d)))
            .Bind(static row => row.Members.Map(member => DomainRule.Of(member, _ => row.Limit)));

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => Zones.Graded(GradingStyle.Linear).Map(PixelPass (zones) => new PixelPass.Point(input, zones));

    private static Seq<Expression<Func<ToneZones, float>>> Zoned(params Seq<string> fields)
        => Seq<Expression<Func<ToneZones, GradingRgbmsw>>>(
                state => state.Zones.Blacks, state => state.Zones.Shadows, state => state.Zones.Midtones, state => state.Zones.Highlights, state => state.Zones.Whites)
            .Bind(zone => fields.Map(field => Expression.Lambda<Func<ToneZones, float>>(Expression.Property(zone.Body, field), zone.Parameters)));
}
