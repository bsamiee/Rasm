using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorDecisionList(ColorTransform.Cdl Correction) : IEffect<ColorDecisionList>, IDomains<ColorDecisionList> {
    public static ColorDecisionList Default { get; } = new(new ColorTransform.Cdl(CdlStyle.FwdNoClamp, Vector3.One, Vector3.Zero, Vector3.One, 1f));

    public static Seq<DomainRule<ColorDecisionList>> Domains { get; } = [
        .. Seq<(Expression<Func<ColorDecisionList, Vector3>> Member, Scale Limit)>(
                (state => state.Correction.Slope, Scale.Free.Within(0d, 4d)),
                (state => state.Correction.Offset, Scale.Free.Within(-1d, 1d)),
                (state => state.Correction.Power, Scale.Free.Within(0.1d, 4d)))
            .Bind(static row => DomainRule.Each(row.Member, _ => row.Limit, channel => channel.X, channel => channel.Y, channel => channel.Z)),
        DomainRule.Of((ColorDecisionList state) => state.Correction.Saturation, static _ => Scale.Free.Within(0d, 4d)),
    ];

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this == Default ? Option<PixelPass>.None : AgXBase.Log.Map(space => input.Transformed(space.Around(context.Encoding, Correction)));
}
