using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Editing;
using Rasm.Imaging;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal;
using Rasm.Metal.Denoising;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.Storage.Serialization;
using Rhino;
using Rhino.DocObjects.SnapShots;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Darkroom.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DocumentGrade(EffectChain Stack, Option<Guid> ActiveLook) {
    internal static DictionaryCodec<Option<Guid>> Active { get; } = DictionaryCodec.Json<Option<Guid>>(nameof(ActiveLook), 1);

    internal static StateSource<DocumentGrade> Of(RhinoDoc doc, Option<Redraw> redraw = default)
        => StateSource.Of(Read(doc), EffectList.Changed(doc).Feed,
            commit => Commits.Commit(doc, commit.Name,
                from prior in Read(doc)
                from next in IO.lift(commit.Change(prior))
                from stored in EffectList.Stored<GradeEffect, EffectChain>(doc)
                from written in Written(doc, stored == Some(next.Stack), prior.ActiveLook == next.ActiveLook, next)
                select written, redraw, echo: true).Map(unit));

    internal static IO<DocumentGrade> Read(RenderSettingsSource target)
        => RenderSettingsSource.Read(target, static settings => {
            RenderSettingsSource source = new RenderSettingsSource.Detached(settings);
            return from stack in EffectList.State<GradeEffect, EffectChain>(source)
                   from active in RenderSettingsSource.Dictionary(source).Load(Active)
                   select new DocumentGrade(stack, active.IfNone(Option<Guid>.None));
        }).OnMainThread;

    internal IO<Unit> Write(RhinoDoc doc) => StackEffect.Write<GradeEffect>(doc, Stack, Selected(ActiveLook));

    private static IO<Unit> Written(RhinoDoc doc, bool sameStack, bool sameLook, DocumentGrade next)
        => (sameStack, sameLook) switch {
            (true, true) => unitIO,
            (true, false) => RenderSettingsSource.Edit(doc, Selected(next.ActiveLook)),
            (false, true) => StackEffect.Write<GradeEffect>(doc, next.Stack),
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
        public (Picture Pass, EffectContext Context) LightStep
            => graph.Steps
                .TakeWhile(static step => step.Effect.Kind.Stage == EffectStage.SceneLight).Last
                .Map(static step => (Pass: step.Mixed, step.Context))
                .IfNone(() => (graph.Steps.Head.Map(static step => step.Input).IfNone(graph.Root), graph.Start));
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Guid("439c2d1c-2cbb-4136-aba8-5bdb6e431ef1")]
[SupportedOSPlatform("macos")]
[CustomPostEffect(PostEffectType.Early, nameof(Darkroom), PostEffectStyles.ExecuteForProductionRendering | PostEffectStyles.ExecuteForRealtimeRendering
    | PostEffectStyles.DefaultShown | PostEffectStyles.DefaultOn)]
internal sealed class GradeEffect : StackEffect<GradeEffect>, IDefined<StackDefinition> {
    private static readonly Lazy<Fin<MetalRenderer>> s_renderer = new(static () =>
        use(MetalRenderer.Default).Bind(static renderer => renderer.With(OpenImageDenoise.Open)).Bracket().RunSafe());

    internal static IO<MetalRenderer> Renderer { get; } = IO.lift(static () => s_renderer.Value);

    public static StackDefinition Definition { get; } = new(EffectCatalog.Standard) {
        Sections = [EffectRows.Section],
        Run = static (document, stack) =>
            from settings in PlugInSettings.Stored.Read
            from renderer in Renderer
            select new StackRun(document, stack) {
                Samples = settings.Samples,
                Renderer = renderer,
                SourceDenoise = Conversions.Present(settings.DenoiseCompleted, new Denoise()),
            },
    };

    internal static IO<Unit> Snapshots
        => IO.lift(static () => Session.PlugIn.Map(static plugIn => new SnapshotDefinition<DocumentGrade, Unit>(
                new Guid(0x6affd2cd, 0x7fc8, 0x41fb, 0x8c, 0x42, 0x79, 0x67, 0x63, 0x65, 0x60, 0xb3), plugIn.Name, SnapShotsClient.RenderingCategory) {
            Document = new SnapshotRecord<RhinoDoc, DocumentGrade>(
                    TypeCode: 0x5244_5353u,
                    Codec: DictionaryCodec.Of(nameof(EffectChain), 7, StoreCodec.Json<DocumentGrade>(EffectCatalog.Standard.Info.Options)),
                    Read: static doc => DocumentGrade.Read(doc),
                    Write: static (doc, snapshot) => snapshot.Write(doc)),
        }))
            .Bind(static snapshots => snapshots.Register);

    internal static IO<Unit> Requested
        => DocumentEvents.Each(static doc => EffectList.State<GradeEffect, EffectChain>(doc)
            .Bind(stack => ChannelRequest.Include(doc, stack.Channels)).OnMainThread, HeadlessSources.All);
}
