using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StackDefinition(EffectCatalog Catalog) {
    public Option<Preference<EffectChain>> Saved { get; init; }
    public Seq<Func<RhinoDoc, StateSource<EffectChain>, HostView.Section>> Sections { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Func<Option<RhinoDoc>, EffectChain, IO<StackRun>> Run { get; init; } = static (document, stack) => IO.pure(new StackRun(document, stack));

    [SupportedOSPlatform("macos")]
    internal EffectDefinition<EffectChain> Effect
        => new(Catalog.Initial) {
            Gpu = Fin.Succ<Func<EffectChain, EffectFrame<IMTLTexture>, IO<IMTLCommandBuffer>>>((stack, frame) =>
                Run(frame.Document, stack).Bind(run => (run with { Time = frame.Time, Rendering = frame.Rendering }).Encoded(frame))),
            Saved = Saved,
            Needs = static stack => stack.Channels,
            Runs = static stack => stack.Effects.Exists(static effect => effect.Runs),
            Sections = Sections,
            Help = Help,
            Codec = Catalog.Info,
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public abstract class StackEffect<TSelf> : DefinedEffect<TSelf, EffectChain>, IDefinesEffect<EffectChain>
    where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new() {

    // --- [DEFINITION]

    static EffectDefinition<EffectChain> IDefinesEffect<EffectChain>.DefineEffect() => TSelf.Definition.Effect;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class StackEffect {
    public static StateSource<EffectChain> Of<TSelf>(RhinoDoc doc) where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => new(
            Read: EffectList.State<TSelf, EffectChain>(doc).Map(static stack => Seq(stack)),
            Changed: EffectList.Changed(doc).Feed,
            Write: commit => Commits.Commit(doc, commit.Name,
                    from current in EffectList.State<TSelf, EffectChain>(doc)
                    from next in IO.lift(commit.Change(current))
                    from written in Write<TSelf>(doc, next)
                    select unit, echo: true)
                .Map(unit));

    public static IO<Unit> Write<TSelf>(RhinoDoc doc, EffectChain stack, params Seq<Step<RenderSettings>> steps)
        where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => from edit in IO.lift(ListEdit.State<TSelf, EffectChain>(stack))
           from written in RenderSettingsSource.Edit(doc, [EffectList.Staged(edit), ChannelRequest.Including(stack.Channels), .. steps])
           select written;
}
