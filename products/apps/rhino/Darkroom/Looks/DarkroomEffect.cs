using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Interface;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;
using Rhino.DocObjects.SnapShots;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Darkroom.Looks;

// --- [COMPOSITION] ---------------------------------------------------------------------

[Guid("439c2d1c-2cbb-4136-aba8-5bdb6e431ef1"), SupportedOSPlatform("macos")]
[CustomPostEffect(PostEffectType.Early, nameof(Darkroom), PostEffectStyles.ExecuteForProductionRendering | PostEffectStyles.ExecuteForRealtimeRendering
    | PostEffectStyles.DefaultShown | PostEffectStyles.DefaultOn)]
internal sealed class DarkroomEffect : StackEffect<DarkroomEffect>, IDefined<StackDefinition> {
    private const uint SnapshotType = 0x5244_5353u;

    public static StackDefinition Definition { get; } = new(EffectCatalog.Standard) {
        Sections = [EffectRows.Section],
        Run = static (document, stack) => DarkroomSettings.Stored.Read.Map(settings => new StackRun(document, stack) { Samples = settings.Samples }),
    };

    // --- [LOADS]

    internal static IO<Unit> Snapshots
        => IO.lift(static () => Session.PlugIn.Map(static plugIn => new SnapshotDefinition<EffectChain, Unit>(
                new Guid(0x6affd2cd, 0x7fc8, 0x41fb, 0x8c, 0x42, 0x79, 0x67, 0x63, 0x65, 0x60, 0xb3), plugIn.Name, SnapShotsClient.RenderingCategory) {
            Document = new SnapshotRecord<RhinoDoc, EffectChain>(
                    SnapshotType,
                    DictionaryCodec<EffectChain>.Of(nameof(EffectChain), 6, EffectCatalog.Standard.Info),
                    static doc => EffectList.State<DarkroomEffect, EffectChain>(doc),
                    static (doc, stack) => EffectList.Edit(doc, ListEdit.State<DarkroomEffect, EffectChain>(stack))),
        }))
            .Bind(static snapshots => snapshots.Register);

    internal static IO<Unit> Requested
        => DocumentEvents.PropertiesChanged.Within(
                static args => EffectList.State<DarkroomEffect, EffectChain>(args.Document).Bind(stack => ChannelRequest.Include(args.Document, stack.Channels)),
                Delivery.Started)
            .Scoped();
}
