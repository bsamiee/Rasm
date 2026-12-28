using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PipelinePosition(PostEffectType Stage) {
    [Description("Gamma the pixels hold already")] public Option<float> Applied { get; init; }
    [Description("Gamma an effect after this one applies")] public Option<float> Pending { get; init; }
    [Description("Tone mapper that runs in the pipeline")] public Option<Guid> ToneMapper { get; init; }

    public static Fin<PipelinePosition> Of(PostEffectType stage, Guid effect, Seq<Guid> order, Option<float> gamma, Option<Guid> toneMapper) {
        int at = order.AsSpan().IndexOf(PostEffectUuids.Gamma);
        bool applied = at >= 0 && order.AsSpan().IndexOf(effect) > at;
        Option<float> running = gamma.Filter(_ => at >= 0);
        return Fault.Unless(running.ForAll(static exponent => exponent is > 0f and < float.PositiveInfinity), RhinoReason.OutOfRange, gamma)
            .Map(_ => new PipelinePosition(stage) {
                Applied = running.Filter(_ => applied),
                Pending = running.Filter(_ => !applied),
                ToneMapper = toneMapper.Filter(id => order.AsSpan().Contains(id)),
            });
    }
}
