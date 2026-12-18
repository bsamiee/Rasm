using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Interface;
using Rasm.Data;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.DocObjects.SnapShots;
using Rhino.Render.PostEffects;

namespace Darkroom.Looks;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DarkroomSnapshot(EffectChain Stack, Option<Guid> ActiveLook) {
    internal static DictionaryCodec<Option<Guid>> Active { get; } = DictionaryCodec.Json<Option<Guid>>(nameof(ActiveLook), 1);

    internal static IO<DarkroomSnapshot> Read(RhinoDoc doc)
        => from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from active in RenderSettingsSource.Dictionary(doc).Load(Active)
           select new DarkroomSnapshot(stack, active.IfNone(Option<Guid>.None));

    internal IO<Unit> Write(RhinoDoc doc)
        => from written in StackEffect.Write<DarkroomEffect>(doc, Stack)
           from saved in RenderSettingsSource.Dictionary(doc).Save(Active, ActiveLook)
           select unit;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectStack {
    extension(EffectChain stack) {
        public Option<Effect> Base<T>() where T : class, IEffect<T> => stack.Effects.Find(static effect => effect is Effect<T> && effect.Where == Coverage.Whole);

        public bool IsBase(Effect effect)
            => (effect switch {
                Effect<SceneExposure> => stack.Base<SceneExposure>(),
                Effect<WhiteBalance> => stack.Base<WhiteBalance>(),
                Effect<ContrastGrade> => stack.Base<ContrastGrade>(),
                _ => Option<Effect>.None,
            }).Exists(held => held.Id == effect.Id);

        public ImageFormation Formation
            => (stack.Effects.Choose(static effect => Optional(effect as Effect<ImageFormation>)
                    .Filter(static formation => formation.Runs).Map(static formation => formation.State)).Last
                || stack.Effects.Choose(static effect => Optional(effect as Effect<ImageFormation>).Map(static formation => formation.State)).Last)
                .IfNone(ImageFormation.Default);
    }

    extension(EffectGraph graph) {
        public (PixelPass Pass, EffectContext Context) LightStep
            => graph.Steps
                .TakeWhile(static step => step.Effect.Kind.Stage == EffectStage.SceneLight).Last
                .Map(static step => (Pass: step.Mixed, step.Context))
                .IfNone(() => (graph.Steps.Head.Map(static step => step.Input).IfNone(graph.Root), graph.Start));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[Guid("439c2d1c-2cbb-4136-aba8-5bdb6e431ef1")]
[SupportedOSPlatform("macos")]
[CustomPostEffect(PostEffectType.Early, nameof(Darkroom), PostEffectStyles.ExecuteForProductionRendering | PostEffectStyles.ExecuteForRealtimeRendering
    | PostEffectStyles.DefaultShown | PostEffectStyles.DefaultOn)]
internal sealed class DarkroomEffect : StackEffect<DarkroomEffect>, IDefined<StackDefinition> {
    public static StackDefinition Definition { get; } = new(EffectCatalog.Standard) {
        Sections = [EffectRows.Section],
        Run = static (document, stack) => DarkroomSettings.Stored.Read.Map(settings => new StackRun(document, stack) { Samples = settings.Samples }),
    };

    // --- [LOADS]

    internal static IO<Unit> Snapshots
        => IO.lift(static () => Session.PlugIn.Map(static plugIn => new SnapshotDefinition<DarkroomSnapshot, Unit>(
                new Guid(0x6affd2cd, 0x7fc8, 0x41fb, 0x8c, 0x42, 0x79, 0x67, 0x63, 0x65, 0x60, 0xb3), plugIn.Name, SnapShotsClient.RenderingCategory) {
            Document = new SnapshotRecord<RhinoDoc, DarkroomSnapshot>(
                    TypeCode: 0x5244_5353u,
                    Codec: DictionaryCodec.Of(nameof(EffectChain), 7, StoreCodec.Json<DarkroomSnapshot>(EffectCatalog.Standard.Info.Options)),
                    Read: DarkroomSnapshot.Read,
                    Write: static (doc, snapshot) => snapshot.Write(doc)),
        }))
            .Bind(static snapshots => snapshots.Register);

    internal static IO<Unit> Requested
        => DocumentEvents.PropertiesChanged.Marks().Within(
                static serial => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).OnMainThread
                    .Bind(found => found.Traverse(static doc => EffectList.State<DarkroomEffect, EffectChain>(doc)
                        .Bind(stack => ChannelRequest.Include(doc, stack.Channels))).As()).Map(unit),
                Delivery.Started)
            .Scoped();
}
