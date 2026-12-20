using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Interface.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Skia.Editing;
using Rasm.Storage.Serialization;
using Rhino.DocObjects.SnapShots;
using Rhino.Render.PostEffects;
using Rhino.Render;
using Rhino;

namespace Darkroom.Looks;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DarkroomSnapshot(EffectChain Stack, Option<Guid> ActiveLook) {
    internal static DictionaryCodec<Option<Guid>> Active { get; } = DictionaryCodec.Json<Option<Guid>>(nameof(ActiveLook), 1);

    internal static StateSource<DarkroomSnapshot> Of(RhinoDoc doc, Option<Redraw> redraw = default)
        => new(Read(doc).Map(static snapshot => Seq(snapshot)), EffectList.Changed(doc).Feed,
            commit => Commits.Commit(doc, commit.Name,
                from prior in Read(doc)
                from next in IO.lift(commit.Change(prior))
                from written in prior.Edited(doc, next)
                select written, redraw, echo: true).Map(unit));

    internal static IO<DarkroomSnapshot> Read(RenderSettingsSource target)
        => RenderSettingsSource.Read(target, static settings => {
            RenderSettingsSource source = new RenderSettingsSource.Detached(settings);
            return from stack in EffectList.State<DarkroomEffect, EffectChain>(source)
                   from active in RenderSettingsSource.Dictionary(source).Load(Active)
                   select new DarkroomSnapshot(stack, active.IfNone(Option<Guid>.None));
        }).OnMainThread;

    internal IO<Unit> Write(RhinoDoc doc) => StackEffect.Write<DarkroomEffect>(doc, Stack, Selected(ActiveLook));

    private IO<Unit> Edited(RhinoDoc doc, DarkroomSnapshot next)
        => (Stack == next.Stack, ActiveLook == next.ActiveLook) switch {
            (true, true) => unitIO,
            (true, false) => RenderSettingsSource.Edit(doc, Selected(next.ActiveLook)),
            (false, true) => StackEffect.Write<DarkroomEffect>(doc, next.Stack),
            (false, false) => next.Write(doc),
        };

    private static Step<RenderSettings> Selected(Option<Guid> active)
        => Step.Write<RenderSettings>(settings => DictionaryOwner.Of(IO.pure(settings)).Save(Active, active));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectStack {
    extension(EffectChain stack) {
        public Option<Effect> Base<T>() where T : class, IEffect<T>
            => stack.Effects.Find(static effect => effect is Effect<T> { Plain: true });

        public bool IsBase(Effect effect)
            => (effect switch {
                Effect<SceneExposure> => stack.Base<SceneExposure>(),
                Effect<WhiteBalance> => stack.Base<WhiteBalance>(),
                Effect<ContrastGrade> => stack.Base<ContrastGrade>(),
                Effect<ToneZones> => stack.Base<ToneZones>(),
                _ => Option<Effect>.None,
            }).Exists(held => held.Id == effect.Id);

        public ImageFormation Formation {
            get {
                (Option<ImageFormation> running, ImageFormation last) = stack.Effects.OfType<Effect<ImageFormation>>().Aggregate((Running: Option<ImageFormation>.None, Last: ImageFormation.Default),
                    static (prior, effect) => (Conversions.Present(effect.Runs, effect.State) || prior.Running, effect.State));
                return running.IfNone(last);
            }
        }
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
        Run = static (document, stack) => DarkroomSettings.Stored.Read.Map(settings => new StackRun(document, stack) {
            Samples = settings.Samples,
            SourceDenoise = Conversions.Present(settings.DenoiseCompleted, new Denoise()),
        }),
    };

    // --- [LOADS]

    internal static IO<Unit> Snapshots
        => IO.lift(static () => Session.PlugIn.Map(static plugIn => new SnapshotDefinition<DarkroomSnapshot, Unit>(
                new Guid(0x6affd2cd, 0x7fc8, 0x41fb, 0x8c, 0x42, 0x79, 0x67, 0x63, 0x65, 0x60, 0xb3), plugIn.Name, SnapShotsClient.RenderingCategory) {
            Document = new SnapshotRecord<RhinoDoc, DarkroomSnapshot>(
                    TypeCode: 0x5244_5353u,
                    Codec: DictionaryCodec.Of(nameof(EffectChain), 7, StoreCodec.Json<DarkroomSnapshot>(EffectCatalog.Standard.Info.Options)),
                    Read: static doc => DarkroomSnapshot.Read(doc),
                    Write: static (doc, snapshot) => snapshot.Write(doc)),
        }))
            .Bind(static snapshots => snapshots.Register);

    internal static IO<Unit> Requested
        => DocumentEvents.Each(static doc => EffectList.State<DarkroomEffect, EffectChain>(doc)
            .Bind(stack => ChannelRequest.Include(doc, stack.Channels)).OnMainThread, HeadlessSources.All);
}
