using System.Runtime.Versioning;
using Metal;
using Rasm.Editing;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StackDefinition : EffectDefinition<EffectChain> {
    public StackDefinition(EffectCatalog catalog) : base(EffectChain.Empty) {
        Catalog = catalog;
        Needs = static stack => stack.Channels;
        Runs = static stack => stack.Runs;
    }

    public EffectCatalog Catalog {
        get;
        init => (field, Start, Codec) = (value, value.Initial, value.Info);
    }

    public Func<Option<RhinoDoc>, EffectChain, IO<StackRun>> Run { get; init; } = static (document, stack) => IO.pure(new StackRun(document, stack));

    [SupportedOSPlatform("macos")]
    internal static EffectDefinition<EffectChain> Effect<TSelf>() where TSelf : IDefined<StackDefinition> {
        StackDefinition definition = TSelf.Definition;
        return definition.Gpu.IsSucc ? definition : definition with {
            Gpu = Fin.Succ<Func<EffectChain, EffectFrame, EffectChannels<IMTLTexture>, IO<bool>>>((stack, frame, channels) => (
                from run in definition.Run(frame.Document, stack)
                from submission in Scopes.Acquired(run.Encoded(frame, channels))
                from completed in submission.Traverse(static held => held.Completed.Uninterrupted).As()
                select submission.IsSome).Bracket()),
        };
    }
}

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
