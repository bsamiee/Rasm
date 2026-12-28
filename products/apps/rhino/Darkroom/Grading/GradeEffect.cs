using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Looks;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Imaging;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal;
using Rasm.Metal.Denoising;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Imaging;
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
        => RenderSettingsSource.Read(target, static settings =>
            from stack in EffectList.State<GradeEffect, EffectChain>((RenderSettingsSource)settings)
            from active in IO.lift(() => Active.Read(settings))
            select new DocumentGrade(stack, active.Flatten())).OnMainThread;

    [Description("The grade a person works on: that of the chosen view where it has one of its own, and else this one")]
    internal DocumentGrade For(Option<QueuedRender> view, LookLibrary looks)
        => view.Filter(static entry => entry.Graded)
            .Bind(entry => entry.Stack(looks, Stack).ToOption().Map(stack => new DocumentGrade(stack, entry.Look))).IfNone(this);

    [Description("The grade a person works on, to read, follow and change as one undo step: that of the chosen view where it has one of its own, and else the document's")]
    internal static StateSource<DocumentGrade> Worked(RhinoDoc doc) {
        StateSource<DocumentGrade> document = Of(doc);
        StateSource<ViewList> queue = ViewList.Of(doc);
        StateReading<LookLibrary> looks = LookLibrary.Of(doc);
        StateSource<WorkspaceView> shown = Workspace.ViewOf(doc);
        IO<(DocumentGrade Grade, LookLibrary Looks, Option<QueuedRender> View)> read =
            from grade in Read(doc)
            from library in looks.Read
            from views in ViewList.Read(doc)
            from view in shown.Read
            select (grade, library, view.Head.Bind(static held => held.Entry).Bind(id => views.Entries.Find(entry => entry.Id == id)).Filter(static entry => entry.Graded));
        return StateSource.Of(read.Map(static held => held.Grade.For(held.View, held.Looks)), Source.merge(document.Changed, queue.Changed, looks.Changed, shown.Changed),
            commit => read.Bind(held => held.View.Match(
                Some: view => IO.lift(commit.Change(held.Grade.For(held.View, held.Looks))).Bind(next => queue.Write(new Commit<ViewList>(commit.Name, list => list with {
                    Entries = list.Entries.Map(entry => entry.Id == view.Id ? entry.Regraded(next, held.Looks, held.Grade.Stack) : entry).Strict(),
                }))),
                None: () => document.Write(commit))));
    }

    internal static IO<EffectChain> WorkedStack(RhinoDoc doc) => Worked(doc).Read.Map(static held => held.Head.Map(static grade => grade.Stack).IfNone(EffectChain.Empty));

    internal IO<Unit> Write(RhinoDoc doc) => EffectList.Write<GradeEffect, EffectChain>(doc, Stack, Active.Save<RenderSettings>(ActiveLook));

    private static IO<Unit> Written(RhinoDoc doc, bool sameStack, bool sameLook, DocumentGrade next)
        => (sameStack, sameLook) switch {
            (true, true) => unitIO,
            (true, false) => RenderSettingsSource.Edit(doc, Active.Save<RenderSettings>(next.ActiveLook)),
            (false, true) => EffectList.Write<GradeEffect, EffectChain>(doc, next.Stack),
            (false, false) => next.Write(doc),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectStack {
    extension(EffectChain stack) {
        public Option<Effect> Base<T>() where T : class, IEffect<T>
            => EffectCatalog.Standard.Kinds.Find(static kind => kind is EffectKind<T>).Bind(kind => stack.Effects.Find(effect => effect.Plain && effect.Kind == kind));

        public bool IsBase(Effect effect)
            => (effect switch {
                Effect<SceneExposure> => stack.Base<SceneExposure>(),
                Effect<WhiteBalance> => stack.Base<WhiteBalance>(),
                Effect<GradingPrimary> => stack.Base<GradingPrimary>(),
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
internal sealed class GradeEffect : DefinedEffect<GradeEffect, EffectChain>, IDefined<EffectDefinition<EffectChain>> {
    private static readonly Lazy<Fin<MetalRenderer>> s_renderer = new(static () =>
        use(MetalRenderer.Default).Bind(static renderer => renderer.With(OpenImageDenoise.Open)).Bracket().RunSafe());

    internal static IO<MetalRenderer> Renderer { get; } = IO.lift(static () => s_renderer.Value);

    public static EffectDefinition<EffectChain> Definition { get; } = StackRun.Effect(EffectCatalog.Standard, Run) with { Sections = [EffectRows.Section] };

    internal static IO<StackRun> Run(Option<RhinoDoc> document, EffectChain stack)
        => from settings in PlugInSettings.Stored.Read
           from renderer in Renderer
           select new StackRun(document, stack) {
               Renderer = renderer,
               SourceDenoise = Conversions.Present(settings.DenoiseCompleted, new Denoise()),
               Supplied = SolvedMatter.Supplied,
               Noted = static _ => unitIO,
           };

    internal static IO<Unit> Snapshots
        => IO.lift(static () => Session.PlugIn.Map(static plugIn => new SnapshotDefinition(
                new Guid(0x6affd2cd, 0x7fc8, 0x41fb, 0x8c, 0x42, 0x79, 0x67, 0x63, 0x65, 0x60, 0xb3), plugIn.Name, SnapShotsClient.RenderingCategory)
            .OfDocument(new SnapshotRecord<RhinoDoc, DocumentGrade>(
                DictionaryCodec.Of(nameof(EffectChain), 7, StoreCodec.Json<DocumentGrade>(EffectCatalog.Standard.Info.Options)),
                static doc => DocumentGrade.Read(doc),
                static (doc, snapshot) => snapshot.Write(doc)) { TypeCode = 0x5244_5353u })))
            .Bind(static snapshots => snapshots.Register);

    internal static IO<Unit> Requested
        => DocumentEvents.Each(static doc => EffectList.State<GradeEffect, EffectChain>(doc)
            .Bind(stack => ChannelRequest.Include(doc, stack.Channels)).OnMainThread, HeadlessSources.All);
}
