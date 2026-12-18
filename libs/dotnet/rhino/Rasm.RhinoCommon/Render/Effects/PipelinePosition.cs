using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PipelinePosition(PostEffectType Stage) {
    public Option<Transfer> Applied { get; init; }
    public Option<Transfer> Pending { get; init; }
    public bool Forms { get; init; } = true;

    // --- [STAGES]

    public EffectStage From => Stage is PostEffectType.Late ? EffectStage.Display : EffectStage.SceneLight;

    public EffectStage Through => Forms ? EffectStage.Display : EffectStage.SceneLight;

    public bool Holds(Effect effect) => effect.Kind.Stage >= From && effect.Kind.Stage <= Through;

    public Fin<EffectChain> Sliced(EffectChain stack) => stack.Effects.ForAll(Holds) ? stack : EffectChain.Validated(stack.Effects.Filter(Holds).Strict(), stack.Unread);

    // --- [SIGNALS]

    public EffectContext Entered(EffectContext context)
        => Applied.Match(
            Some: signal => context with { Signal = signal, DisplayReferred = true },
            None: () => context with { DisplayReferred = Stage is PostEffectType.Late });

    public PixelPass Left(EffectGraph graph)
        => Applied.Match(
            Some: applied => graph.Root.Converted(graph.Context.Encoding, graph.Context.Encoding with { Transfer = applied }),
            None: () => Pending.Filter(_ => graph.Context.Signal is not Transfer.Linear)
                .Fold(graph.Root, static PixelPass (root, gamma) => new PixelPass.Point(root, gamma.Decode)));

    // --- [READS]

    public static Fin<PipelinePosition> Of(PostEffectType stage, Guid effect, Seq<Guid> order, Option<float> gamma, Option<Guid> toneMapper)
        => from encoding in gamma.Filter(_ => order.Exists(static id => id == PostEffectUuids.Gamma))
               .Traverse(static exponent => Transfer.Gamma.Of(exponent)).As()
               .Map(static found => found.Map<Transfer>(static held => held))
           let applied = order.Exists(id => id == effect) && order.TakeWhile(id => id != effect).Exists(static id => id == PostEffectUuids.Gamma)
           select new PipelinePosition(stage) {
               Applied = encoding.Filter(_ => applied),
               Pending = encoding.Filter(_ => !applied),
               Forms = stage is not PostEffectType.Early
                   || toneMapper.Exists(id => id == PostEffectUuids.ToneMapper_Clamp && order.Exists(listed => listed == id)),
           };
}
