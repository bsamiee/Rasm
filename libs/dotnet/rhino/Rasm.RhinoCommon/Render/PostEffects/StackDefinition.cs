using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Effects;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;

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
            Gpu = Fin.Succ<Func<EffectChain, EffectFrame, EffectChannels<IMTLTexture>, IO<Option<IMTLCommandBuffer>>>>((stack, frame, channels) =>
                definition.Run(frame.Document, stack).Bind(run => run.Encoded(frame, channels)).Bind(static encoded => encoded.Traverse(static buffer =>
                    Scopes.Transfer(IO.pure(buffer), static held => MetalRenderer.Completed(held).Uninterrupted.Map(_ => held))).As())),
        };
    }
}
