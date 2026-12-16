using System.Runtime.Versioning;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StackDefinition(EffectCatalog Catalog) {
    public Option<Preference<EffectChain>> Saved { get; init; }
    public Seq<Func<RhinoDoc, StateSource<EffectChain>, HostView.Section>> Sections { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Func<Option<RhinoDoc>, EffectChain, IO<StackRun>> Run { get; init; } = static (document, stack) => IO.pure(new StackRun(document, stack));
}

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public abstract class StackEffect<TSelf> : DefinedEffect<TSelf, EffectChain>, IDefined<EffectDefinition<EffectChain>>
    where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new() {

    // --- [DEFINITION]

    static EffectDefinition<EffectChain> IDefined<EffectDefinition<EffectChain>>.Definition { get; } = StackEffect.Declared<TSelf>().ThrowIfFail();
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
                    from edited in EffectList.Edit(doc, ListEdit.State<TSelf, EffectChain>(next))
                    from included in ChannelRequest.Include(doc, next.Channels)
                    select unit)
                .Map(static _ => unit));

    internal static Fin<EffectDefinition<EffectChain>> Declared<TSelf>() where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => Derived<TSelf>(Defined<TSelf, StackDefinition>());

    private static Fin<EffectDefinition<EffectChain>> Derived<TSelf>(StackDefinition definition)
        => definition.Catalog.Initial
            .MapFail(static error => Fault.Of(RhinoReason.Invalid, typeof(TSelf), inner: error))
            .Map(initial => new EffectDefinition<EffectChain>(initial) {
                Gpu = Some(new GpuEffect<EffectChain>((stack, frame) =>
                    definition.Run(frame.Document, stack).Bind(run => (run with { Time = frame.Time, Rendering = frame.Rendering }).Encoded(frame)))),
                Saved = definition.Saved,
                Needs = static stack => stack.Channels,
                Runs = static stack => stack.Effects.Exists(static effect => effect.Runs),
                Sections = definition.Sections,
                Help = definition.Help,
                Codec = definition.Catalog.Info,
            });

    private static TDefinition Defined<T, TDefinition>() where T : IDefined<TDefinition> => T.Definition;
}
