using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PipelinePositionImaging {
    extension(PipelinePosition position) {
        public bool Forms => position.Stage is not PostEffectType.Early || position.ToneMapper == Some(PostEffectUuids.ToneMapper_Clamp);

        public EffectStage From => position.Stage is PostEffectType.Late ? EffectStage.Display : EffectStage.SceneLight;

        public EffectStage Through => position.Forms ? EffectStage.Display : EffectStage.SceneLight;

        public bool Holds(Effect effect) => effect.Kind.Stage >= position.From && effect.Kind.Stage <= position.Through;

        public Fin<EffectChain> Sliced(EffectChain stack)
            => stack.Effects.ForAll(effect => position.Holds(effect)) ? stack : EffectChain.Validated(stack.Effects.Filter(effect => position.Holds(effect)).Strict(), stack.Unread);

        public Fin<EffectContext> Entered(EffectContext context)
            => Signal(position.Applied).Map(applied => applied.Match(
                Some: signal => context with { Signal = signal, DisplayReferred = true },
                None: () => context with { DisplayReferred = position.Stage is PostEffectType.Late }));

        public Fin<Picture> Left(EffectGraph graph)
            => (Signal(position.Applied), Signal(position.Pending)).Apply((applied, pending) => applied.Match(
                Some: signal => graph.Root.Converted(graph.Context.Encoding, graph.Context.Encoding with { Transfer = signal }),
                None: () => pending.Filter(_ => graph.Context.Signal is not Transfer.Linear)
                    .Fold(graph.Root, static Picture (root, gamma) => new Picture.Point(root, gamma.Decode)))).As();
    }

    private static Fin<Option<Transfer.Gamma>> Signal(Option<float> gamma) => gamma.Traverse(static exponent => Transfer.Gamma.Of(exponent)).As();
}
