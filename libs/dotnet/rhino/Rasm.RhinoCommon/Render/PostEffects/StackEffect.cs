using System.Runtime.Versioning;
using Rasm.Editing;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public abstract class StackEffect<TSelf> : DefinedEffect<TSelf, EffectChain>, IDefined<EffectDefinition<EffectChain>>
    where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new() {
    static EffectDefinition<EffectChain> IDefined<EffectDefinition<EffectChain>>.Definition => StackDefinition.Effect<TSelf>();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class StackEffect {
    public static StateSource<EffectChain> Of<TSelf>(RhinoDoc doc) where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => StateSource.Of(
            EffectList.State<TSelf, EffectChain>(doc),
            EffectList.Changed(doc).Feed,
            commit => Commits.Commit(doc, commit.Name,
                    from current in EffectList.State<TSelf, EffectChain>(doc)
                    from next in IO.lift(commit.Change(current))
                    from written in Write<TSelf>(doc, next)
                    select unit, echo: true)
                .Map(unit));

    public static IO<Unit> Write<TSelf>(RhinoDoc doc, EffectChain stack, params Seq<Step<RenderSettings>> steps)
        where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => IO.lift(ListEdit.State<TSelf, EffectChain>(stack))
            .Bind(edit => RenderSettingsSource.Edit(doc, EffectList.Staged(edit) + steps));
}
