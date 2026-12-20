using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia.Editing;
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
    internal static EffectDefinition<EffectChain> Effect<TSelf>() where TSelf : IDefined<StackDefinition> {
        StackDefinition definition = TSelf.Definition;
        return new(definition.Catalog.Initial) {
            Gpu = Fin.Succ<Func<EffectChain, EffectFrame, EffectChannels<IMTLTexture>, IO<Option<IMTLCommandBuffer>>>>((stack, frame, channels) =>
                definition.Run(frame.Document, stack).Bind(run => run.Encoded(frame, channels))),
            Saved = definition.Saved,
            Needs = static stack => stack.Channels,
            Runs = static stack => stack.Runs,
            Sections = definition.Sections,
            Help = definition.Help,
            Codec = definition.Catalog.Info,
        };
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public abstract class StackEffect<TSelf> : DefinedEffect<TSelf, EffectChain>, IDefined<EffectDefinition<EffectChain>>
    where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new() {
    static EffectDefinition<EffectChain> IDefined<EffectDefinition<EffectChain>>.Definition => StackDefinition.Effect<TSelf>();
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
        => IO.lift(ListEdit.State<TSelf, EffectChain>(stack))
            .Bind(edit => RenderSettingsSource.Edit(doc, [EffectList.Staged(edit), ChannelRequest.Including(stack.Channels), .. steps]));
}
