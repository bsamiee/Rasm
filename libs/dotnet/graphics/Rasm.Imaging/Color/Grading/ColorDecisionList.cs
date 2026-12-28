using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorDecisionList(ColorTransform.Cdl Correction, LutInput Input) : IEffect<ColorDecisionList>, IDomains<ColorDecisionList> {
    public static ColorDecisionList Default { get; } = new(
        new ColorTransform.Cdl(Vector3.One, Vector3.Zero, Vector3.One, 1f), new LutInput.Log(GradingLog.AgXAllocation));

    public static Seq<DomainRule<ColorDecisionList>> Domains { get; } = [
        .. Seq<(Expression<Func<ColorDecisionList, Vector3>> Member, Scale Limit)>(
                (state => state.Correction.Slope, Scale.Free.Within(0d, 4d)),
                (state => state.Correction.Offset, Scale.Free.Within(-1d, 1d)),
                (state => state.Correction.Power, Scale.Free.Within(0.1d, 4d)))
            .Bind(static row => DomainRule.Each(row.Member, _ => row.Limit, channel => channel.X, channel => channel.Y, channel => channel.Z)),
        DomainRule.Of(static (ColorDecisionList state) => state.Correction.Saturation, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0d, 2d)) }),
    ];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Correction == Default.Correction ? Option<EffectResult>.None
            : Input.Space.Map(space => EffectResult.Graded(input, space.Around(context.Encoding, Correction)));
}
