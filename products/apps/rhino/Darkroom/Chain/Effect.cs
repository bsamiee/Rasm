using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Encoding;
using Rasm.Rhino;
using Rasm.Rhino.Objects;
using Rasm.Rhino.Render.Effects;
using Rhino;
using Rhino.Render.PostEffects;

namespace Darkroom.Chain;

// --- [COMPOSITION] ---------------------------------------------------------------------

[Guid("439c2d1c-2cbb-4136-aba8-5bdb6e431ef1")]
[CustomPostEffect(PostEffectType.Early, "Darkroom",
    PostEffectStyles.ExecuteForProductionRendering | PostEffectStyles.ExecuteForRealtimeRendering | PostEffectStyles.DefaultShown | PostEffectStyles.DefaultOn)]
internal sealed class DarkroomEffect : DefinedEffect<DarkroomEffect, ChainState>, IDefined<EffectDefinition<ChainState>> {
    public static EffectDefinition<ChainState> Definition { get; } = new(ChainState.Default, Encoded) {
        Channels = static state => state.Needs.Map(static role => role.Channel),
        Runs = static state => state.Entries.Exists(static entry => entry.On),
    };

    private static IO<IMTLCommandBuffer> Encoded(ChainState state, EffectFrame frame) =>
        from extent in IO.lift(PixelExtent.Validated(frame.Extent.Width, frame.Extent.Height))
        from doc in IO.lift(Conversions.Required(RhinoDoc.ActiveDoc))
        from scene in ChainScene.Sourced(doc, extent, None)
        from integration in DarkroomPlugIn.Integration
        from filled in GuideRoles.Filled(doc, state.Needs)
        let guides = filled.Filter(role => frame.Guides.ContainsKey(role.Channel))
        from graph in state.Graph(new PixelPass.Frame(), scene.Context(extent, guides, Some(OutputDepth.UInt8), integration) with { Rendering = frame.Rendering })
        from gamma in graph.Context.Formed
            ? Lights.PostProcessGamma(doc).Bind(static exponent => IO.lift(exponent.Traverse(static held => Transfer.Gamma.Of(held)).As()))
            : IO.pure(Option<Transfer.Gamma>.None)
        from encoder in PassEncoder.For(frame.Write.Device)
        from buffer in encoder.Encode(
            gamma.Map(PixelPass (compensated) => new PixelPass.Point(graph.Root, compensated.Decode)).IfNone(graph.Root),
            new FrameTextures(frame.Read, frame.Write, guides.ToFrozenDictionary(static role => role, role => frame.Guides[role.Channel])),
            DarkroomPlugIn.Reported(Some<IProgress<double>>(new Progress<double>(fraction => frame.Progress.Report((int)(fraction * frame.Extent.Height))))))
        select (IMTLCommandBuffer)buffer;
}
