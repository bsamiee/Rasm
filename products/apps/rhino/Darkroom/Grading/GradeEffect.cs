using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Looks;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Imaging;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal;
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

    internal DocumentGrade For(Option<QueuedRender> view, LookLibrary looks)
        => view.Filter(static entry => entry.Graded)
            .Bind(entry => entry.Stack(looks, Stack).ToOption().Map(stack => new DocumentGrade(stack, entry.Look))).IfNone(this);

    internal static IO<(WorkspaceView View, Option<QueuedRender> Chosen, DocumentGrade Grade, LookLibrary Looks, EffectChain Document)> Worked(RhinoDoc doc)
        => from current in LookLibrary.ReadWithGrade(doc)
           from view in Workspace.ViewOf(doc).Read.Map(static views => views.Head.IfNone(static () => new WorkspaceView()))
           from chosen in view.Entry.Traverse(id => ViewList.Find(doc, id)).As().Map(static entry => entry.Flatten())
           select (view, chosen, current.Grade.For(chosen, current.Looks), current.Looks, current.Grade.Stack);

    internal static IO<Unit> Edit(RhinoDoc doc, string name, Func<DocumentGrade, Fin<DocumentGrade>> change, bool everyView = false) {
        IO<Unit> document = Of(doc).Write(new Commit<DocumentGrade>(name, change));
        return everyView ? document : Worked(doc).Bind(held => held.Chosen.Filter(static entry => entry.Graded).Match(
            Some: view => IO.lift(change(held.Grade)).Bind(next => ViewList.Of(doc).Write(new Commit<ViewList>(name, list => list with {
                Entries = list.Entries.Map(entry => entry.Id == view.Id ? entry.Regraded(next, held.Looks, held.Document) : entry).Strict(),
            }))),
            None: () => document));
    }

    internal static IO<EffectChain> WorkedStack(RhinoDoc doc) => Worked(doc).Map(static held => held.Grade.Stack);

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
    extension<T>(Effect<T>) where T : class, IEffect<T> {
        internal static Effect<T> Basis => EffectCatalog.Standard.Find<T>().IfNone(static () => Fault.Of(FinishingReason.Missing, T.Default).Throw<EffectKind<T>>()).First;
    }

    extension(EffectChain stack) {
        public ImageFormation Formation {
            get {
                (Option<ImageFormation> running, ImageFormation last) = stack.Effects.OfType<Effect<ImageFormation>>().Aggregate((Running: Option<ImageFormation>.None, Last: ImageFormation.Default),
                    static (prior, effect) => (Conversions.Present(effect.Runs, effect.State) || prior.Running, effect.State));
                return running.IfNone(last);
            }
        }

        public Option<Effect> Base<T>() where T : class, IEffect<T>
            => EffectCatalog.Standard.Find<T>().Bind(kind => stack.Effects.Find(effect => effect.Plain && effect.Kind == kind));

        internal HashSet<Guid> BaseIds => toHashSet(Seq(stack.Base<SceneExposure>(), stack.Base<WhiteBalance>(), stack.Base<GradingPrimary>(), stack.Base<ToneZones>())
            .Somes().Map(static effect => effect.Id));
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
    internal static IO<MetalRenderer> Renderer { get; } = StackRun.DrawingWith(OpenImageDenoise.Open);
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
