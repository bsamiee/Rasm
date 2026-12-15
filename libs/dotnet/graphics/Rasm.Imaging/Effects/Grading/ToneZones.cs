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
            .Bind(static zone => Seq(
                    (Member: nameof(GradingRgbmsw.Red), Limit: Scale.Free.Within(0d, 2d)),
                    (Member: nameof(GradingRgbmsw.Green), Limit: Scale.Free.Within(0d, 2d)),
                    (Member: nameof(GradingRgbmsw.Blue), Limit: Scale.Free.Within(0d, 2d)),
                    (Member: nameof(GradingRgbmsw.Master), Limit: Scale.Free.Within(0d, 2d)),
                    (Member: nameof(GradingRgbmsw.Start), Limit: Scale.Free.Within(-8d, 8d)),
                    (Member: nameof(GradingRgbmsw.Width), Limit: Scale.Free.Within(-8d, 8d)))
                .Map(row => DomainRule.Of(Expression.Lambda<Func<ToneZones, float>>(Expression.Property(zone.Body, row.Member), zone.Parameters), _ => row.Limit))),
        DomainRule.Of((ToneZones state) => state.Zones.SContrast, static _ => Scale.Free.Within(0.01d, 1.99d)),
    ];

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => Zones.Graded(GradingStyle.Linear).Map(PixelPass (zones) => new PixelPass.Point(input, zones));
}
