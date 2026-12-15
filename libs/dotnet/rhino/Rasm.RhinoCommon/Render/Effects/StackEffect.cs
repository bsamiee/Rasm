using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Effects;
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
    public Option<Preference<EffectStack>> Saved { get; init; }
    public Seq<Func<RhinoDoc, StateSource<EffectStack>, HostView.Section>> Sections { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Func<Option<RhinoDoc>, EffectStack, IO<StackRun>> Run { get; init; } = static (document, stack) => IO.pure(new StackRun(document, stack));
}

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public abstract class StackEffect<TSelf> : DefinedEffect<TSelf, EffectStack>, IDefined<EffectDefinition<EffectStack>>
    where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new() {

    // --- [DEFINITION]

    private static readonly EffectDefinition<EffectStack> s_derived = Derived(Defined<TSelf, StackDefinition>());

    static EffectDefinition<EffectStack> IDefined<EffectDefinition<EffectStack>>.Definition => s_derived;

    private static EffectDefinition<EffectStack> Derived(StackDefinition definition)
        => new(definition.Catalog.Initial) {
            Gpu = Some<Func<EffectStack, EffectFrame<IMTLTexture>, IO<IMTLCommandBuffer>>>((stack, frame) =>
                definition.Run(frame.Document, stack).Bind(run => (run with { Time = frame.Time, Rendering = frame.Rendering }).Encoded(frame))),
            Saved = definition.Saved,
            Needs = static stack => stack.Channels,
            Runs = static stack => stack.Effects.Exists(static effect => effect.Runs),
            Sections = definition.Sections,
            Help = definition.Help,
            Codec = definition.Catalog.Info,
        };

    private static TDefinition Defined<T, TDefinition>() where T : IDefined<TDefinition> => T.Definition;

    // --- [STATE]

    public static StateSource<EffectStack> Of(RhinoDoc doc)
        => new(
            Read: EffectList.State<TSelf, EffectStack>(doc).Map(static stack => Seq(stack)),
            Changed: EffectList.Changed(doc).Source,
            Write: commit => Commits.Commit(doc, commit.Name,
                    from current in EffectList.State<TSelf, EffectStack>(doc)
                    from next in IO.lift(commit.Change(current))
                    from edited in EffectList.Edit(doc, ListEdit.State<TSelf, EffectStack>(next))
                    from included in ChannelRequest.Include(doc, next.Channels)
                    select unit)
                .Map(static _ => unit));
}
