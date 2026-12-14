using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rhino;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Darkroom.Chain;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ChainFrame(ChainState State, ChainScene Scene, Seq<GuideRole> Guides, Option<Transfer.Gamma> Gamma) {

    // --- [CAPTURE]

    public static IO<ChainFrame> Captured(RhinoDoc doc, ChainState state, PixelExtent extent, Option<NodaTime.Duration> time)
        => from scene in ChainScene.Sourced(doc, extent, time, state.Lights)
           from guides in GuideRoles.Filled(doc, state.Needs)
           from gamma in Lights.PostProcessGamma(doc).Bind(static exponent => IO.lift(exponent.Traverse(static held => Transfer.Gamma.Of(held)).As()))
           select new ChainFrame(state, scene, guides, gamma);

    // --- [BINDINGS]

    private static readonly AtomHashMap<Guid, ChainFrame> s_frames = AtomHashMap<Guid, ChainFrame>();

    public IO<T> Within<T>(RhinoDoc doc, Func<Guid, IO<T>> body)
        => Scoped(key => (EffectList.Tune<DarkroomEffect, ChainState>(doc, State with { Frame = Some(key) }).OnUiThread() >> body(key))
            .Finally(EffectList.Tune<DarkroomEffect, ChainState>(doc, State).OnUiThread().Uninterruptible()));

    internal IO<T> Scoped<T>(Func<Guid, IO<T>> body)
        => use(IO.lift(() => {
            Guid id = Guid.NewGuid();
            s_frames.Add(id, this);
            return id;
        }), static id => IO.lift(() => s_frames.Remove(id))).Bind(body).Bracket();

    public static IO<ChainFrame> Bound(ChainState state, PixelExtent extent)
        => state.Frame.Match(
            Some: id => IO.lift(() => s_frames.Find(id).IfNone(() => Standalone(state))),
            None: () => Unbound(state, extent));

    private static IO<ChainFrame> Unbound(ChainState state, PixelExtent extent)
        => from documents in IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Take(2).Strict())
           from matched in documents is [var document]
               ? ChainState.Read(document).Map(current => Conversions.Present(current == state, document))
               : IO.pure(Option<RhinoDoc>.None)
           from captured in matched.Match(
               Some: doc => Captured(doc, state, extent, None),
               None: () => IO.pure(Standalone(state)))
           select captured;

    private static ChainFrame Standalone(ChainState state) => new(state, ChainScene.Default, state.Needs, None);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[Guid("439c2d1c-2cbb-4136-aba8-5bdb6e431ef1")]
[CustomPostEffect(PostEffectType.Early, "Darkroom",
    PostEffectStyles.ExecuteForProductionRendering | PostEffectStyles.ExecuteForRealtimeRendering | PostEffectStyles.DefaultShown | PostEffectStyles.DefaultOn)]
internal sealed class DarkroomEffect : DefinedEffect<DarkroomEffect, ChainState>, IDefined<EffectDefinition<ChainState>> {
    public static EffectDefinition<ChainState> Definition { get; } = new(ChainState.Default, Encoded) {
        Channels = static state => state.Needs.Map<RenderChannel>(static role => new RenderChannel.Standard(role.Channel)),
        CanSynchronize = static state => state.Frame.IsNone,
        Runs = static state => state.Entries.Exists(static entry => entry.Runs),
    };

    private static IO<IMTLCommandBuffer> Encoded(ChainState state, EffectFrame<IMTLTexture> frame)
        => from extent in IO.lift(PixelExtent.Validated(frame.Extent.Width, frame.Extent.Height))
           from captured in ChainFrame.Bound(state, extent)
           from integration in DarkroomPlugIn.Integration
           let guides = captured.Guides.Filter(role => frame.Guides.ContainsKey(RenderWindow.ChannelId(role.Channel)))
           from graph in captured.State.Graph(new PixelPass.Frame(), captured.Scene.Context(extent, guides, Some(OutputDepth.UInt8), integration) with { Rendering = frame.Rendering })
           let gamma = captured.Gamma.Filter(_ => graph.Context.Formed)
           from encoder in PassEncoder.For(frame.Write.Device)
           from buffer in encoder.Encode(
               gamma.Map(PixelPass (compensated) => new PixelPass.Point(graph.Root, compensated.Decode)).IfNone(graph.Root),
               new FrameTextures(frame.Read, frame.Write, guides.ToFrozenDictionary(static role => role, role => frame.Guides[RenderWindow.ChannelId(role.Channel)])),
               Some<IProgress<double>>(new RowProgress(frame.Progress, frame.Extent.Height)))
           select (IMTLCommandBuffer)buffer;
}

file sealed class RowProgress(IProgress<int> rows, int height) : IProgress<double> {
    public void Report(double value) => rows.Report((int)(value * height));
}
