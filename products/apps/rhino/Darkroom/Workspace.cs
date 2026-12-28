using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Lighting;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LookDraft(Guid Id, string Name, LookPlace Place, EffectChain Stack) {
    public Option<LookBasis> Basis { get; init; }
    public Seq<LookControl> Controls { get; init; }

    public static LookDraft Of(string name, LookPlace place, EffectChain stack) => new(Guid.CreateVersion7(), name, place, stack);

    public static LookDraft Suggested(Workspace workspace) {
        CultureInfo culture = LocalText.Culture;
        (double Weight, string Change) Difference(Effect effect, Effect previous)
            => (effect, previous) switch {
                (Effect<WhiteBalance> next, Effect<WhiteBalance> prior) => (double.Abs(double.Log2(next.State.White.Cct / prior.State.White.Cct)),
                    Wording.Write(culture, next.State.White.Cct > prior.State.White.Cct ? "Look.Cooler" : "Look.Warmer")),
                (Effect<SceneExposure> next, Effect<SceneExposure> prior) => (double.Abs(next.State.Stops - prior.State.Stops),
                    Wording.Write(culture, next.State.Stops > prior.State.Stops ? "Look.Lighter" : "Look.Darker")),
                _ => (double.Abs(effect.Mix - previous.Mix), effect.Kind.Name),
            };

        return workspace.BaseLook.Match(
            Some: look => Of(toSeq(workspace.Stack.Effects.Choose(effect => look.Effects.Find(effect.Id).Filter(previous => previous != effect)
                    .Map(previous => Difference(effect, previous)))
                .OrderByDescending(static item => item.Weight)).Head
                .Map(item => Wording.Write(culture, "Look.Changed", ("look", look.DisplayName(culture)), ("change", item.Change)))
                .IfNone(() => look.DisplayName(culture)),
                look.Place.Writable ? look.Place : LookPlace.Document, workspace.Stack) with { Basis = Some(new LookBasis(look.Id, look.Effects)) },
            None: () => Of(Wording.Write(culture, "Look.New"), LookPlace.Document, workspace.Stack));
    }
}

internal closed record SheetState(Option<Guid> Seen) {
    internal sealed record Closed(Option<Guid> Seen) : SheetState(Seen);
    internal sealed record Compare(Option<Guid> Seen, Option<Guid> Target = default) : SheetState(Seen);
    internal sealed record Results(Option<Guid> Seen) : SheetState(Seen);
}

internal sealed record WorkspaceView {
    internal Option<Guid> SceneLight { get; init; }
    public Seq<Guid> Open { get; init; }
    public bool ViewsStrip { get; init; }
    public bool ShowViewport { get; init; }
    public Option<Guid> ModelReference { get; init; }
    public Option<ViewportComparison> ViewportComparison { get; init; }
    public Seq<StyleVariation> StyleVariations { get; init; }
    public Option<PictureTool> Tool { get; init; }
    public UnitPoint Spot { get; init; } = UnitPoint.Center;
    public Option<PicturePreview> Preview { get; init; }
    public SheetState Sheet { get; init; } = new SheetState.Closed(None);
    public Option<LookDraft> Naming { get; init; }
    public bool CornerHeld { get; init; }
    public bool PlacingCamera { get; init; }
    public bool Plain { get; init; }
    public bool Loupe { get; init; }
    public Option<UnitRect> Region { get; init; }
    public HashSet<Guid> LeftOut { get; init; }
    internal Option<Guid> DeliveryRun { get; init; }
    public ScopeKind Scope { get; init; } = ScopeKind.Histogram;
    public WaveformSignal Waveform { get; init; } = WaveformSignal.Luma;
    public Option<WaveformCell> ScopeColumn { get; init; }
    public HashSet<Key> Visible { get; init; }
    public Option<Guid> Entry { get; init; }
    internal Option<(Guid Entry, int Frame)> CameraFrame { get; init; }
    internal CameraLoop CameraLoop { get; init; }
    internal double CameraSpeed { get; init; } = 1d;
    internal bool CameraFields { get; init; } = true;
    internal Option<(Guid Entry, bool Target)> PlanPath { get; init; }

    internal Option<CameraPlayback> CameraPlayback { get; init; }
    public int Moment { get; init; }
    internal HashMap<int, KeptGeneration> PinnedPrints { get; init; }
    internal Option<EffectChain> PinnedGrade { get; init; }
    public Option<OutputProof> OutputProof { get; init; }
    public Option<Guid> DismissedStop { get; init; }
    public Option<RenderSize> Size { get; init; }

    internal bool AcceptsPreview => ViewportComparison.IsNone && Tool.ForAll(static tool => tool is PictureTool.Layers { Channel.IsNone: true });
    internal Option<PicturePreview> Proof => Preview.Filter(_ => AcceptsPreview);
    internal Option<CompareSide.Model> ComparedModel => Held<PictureTool.Compare>()
        .Bind(static compare => compare.Against is CompareSide.Model model ? Some(model) : None);

    internal EffectChain DisplayGrade(EffectChain stack)
        => Plain ? EffectChain.Empty : Proof.Map(preview => preview.Applied(stack)).IfNone(stack);

    public Option<TTool> Held<TTool>() where TTool : PictureTool => Tool.Bind(static tool => tool is TTool held ? Some(held) : None);

    public WorkspaceView Kept(HashSet<Guid> ready, Seq<QueuedRender> prints)
        => this with { LeftOut = LeftOut.Except(ready).Union(toHashSet(prints.Filter(print => !print.Active && ready.Contains(print.Id)).Map(static print => print.Id))) };
}

internal sealed record Workspace(
    RhinoDoc Document, EffectChain Stack, Option<Guid> ActiveLook, LookLibrary Looks, ViewList Queue,
    RunReading Run, DeliveryReading Delivery, PictureReading Picture, WorkspaceView View) {
    private static readonly ConditionalWeakTable<RhinoDoc, StateSource<WorkspaceView>> s_views = [];
    private static readonly Unicolour s_outline = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private static readonly Unicolour s_missing = new(ColourSpace.Rgb, 1d, 0.22d, 0.12d);

    internal Seq<LightState> SceneLights { get; init; }

    // --- [READINGS]

    public Option<Effect> LastOpen => View.Open.Rev().Choose(Stack.Find).Head;
    public Option<Looks.Look.Stack> BaseLook => ActiveLook.Match(
        Some: Looks.FindStack,
        None: () => Looks.Matching(Stack));
    public bool LookChanged => BaseLook.Exists(look => !look.Matches(Stack));

    public string LookHeading(CultureInfo culture)
        => BaseLook.Map(look => look.DisplayName(culture)).IfNone(() => Wording.Write(culture, ActiveLook.IsSome
            ? "Views.UnavailableLook" : Stack == EffectChain.Empty || Stack == EffectCatalog.Standard.Initial ? "Light.AsRendered" : "Strip.Edits"));

    public string OwnerName(Guid id) => Wording.OwnerName(Document, id).IfNone(() => id.ToString("D", CultureInfo.InvariantCulture));

    public EffectChain EffectiveStack => View.DisplayGrade(Stack);

    public Fin<EffectChain> ViewStack => Chosen.Match(
        Some: entry => entry.Stack(Looks, Stack),
        None: () => Stack);

    public Option<QueuedRender> Chosen => View.Entry.Bind(id => Queue.Entries.Find(entry => entry.Id == id));

    public QueuedRender Now
        => View.Region.Fold(Chosen.IfNone(() => View.Size.Fold(Queue.Draft(new RenderView.Active()), static (draft, size) => draft with { Size = size })),
            static (entry, area) => entry with { Region = new RenderRegion.Share(area) });

    public Option<SunWindow> Sun {
        get => Chosen.Bind(static entry => entry.Series).Bind(static series => series.Sun);
        init
            => Queue = Chosen.Match(
            Some: entry => Queue.Replaced(entry with { Series = entry.Series.Map(series => value.Fold(series, static (held, window) => held.Sunned(window))) }), None: Queue);
    }

    public bool Walking => Picture.Tolerance.Exists(Picture.Walking);
    public bool ShowingModel => Picture.Frame.IsSome && !RenderingPreview && !View.Plain && View.ModelReference == Some(Picture.SourceId);
    public bool RenderingPreview => !Run.InProgress && Picture.Active.IsSome;
    public bool CanRender => !Run.Running && Picture.Active.IsNone;
    public bool CanPreview => Picture.Frame.IsSome && Picture.Active.IsNone && !Walking && !ShowsSheet
        && !View.Plain && !View.CornerHeld && View.AcceptsPreview && View.Preview.IsNone;
    public bool StoppedBanner => Picture.Stopped.Exists(stopped => View.DismissedStop != Some(stopped.Id));

    public bool HasWordsPill(SessionView session)
        => !ShowsSheet && !Run.InProgress
            && (View.ViewportComparison.IsSome || Walking || StoppedBanner || Picture.Active.IsSome || (session.Tool == PanelInterface.Picture && View.Tool.Exists(static tool =>
                tool is PictureTool.Strip or PictureTool.Part or PictureTool.Vary or PictureTool.HuePick or PictureTool.Compare or PictureTool.Frame or PictureTool.Changes)));

    public bool ShowsResults
        => !Run.InProgress && (View.Sheet is SheetState.Results || (View.Sheet is SheetState.Closed
        && Run.Work.Exists(work => work.Finished && Some(work.Id) != View.Sheet.Seen)));

    public bool ShowsSheet => View.Sheet is SheetState.Compare || ShowsResults;

    public Seq<QueuedRender> Prints => Queue.Entries.Filter(entry => Run.Kept.ContainsKey(entry.Id) && Run.TakeOf(entry.Id).ForAll(static take => take.SkippedAt.IsNone));

    public Seq<QueuedRender> FinishedPrints => Run.Work.IsSome ? Run.Entries.Filter(entry => Run.HasKept(entry.Id)).Strict() : Prints;

    public Seq<QueuedRender> Proofs => Run.Work.IsSome ? Run.Entries : Prints;

    public bool UsesRunPrints => ShowsResults || View.DeliveryRun.IsSome;

    public Seq<QueuedRender> Deliverable => (UsesRunPrints
        ? ShowsResults || View.DeliveryRun == Run.Work.Map(static work => work.Id) ? FinishedPrints : [] : Prints)
        .Filter(entry => !View.LeftOut.Contains(entry.Id));

    public Workspace CloseSheet() => this with { View = View with { Sheet = new SheetState.Closed(Run.Work.Map(static item => item.Id) || View.Sheet.Seen), Preview = None } };

    public StripContent PictureStrip
        => LastOpen.Bind(static effect => effect.Kind.Strength.Map<StripContent>(member => new StripContent.Strengths(new StripSource.Strengths(effect.Id, member.Key))))
            .IfNone(static () => new StripContent.Looks());

    public Option<StripContent> Strip(SessionView session)
        => session switch {
            _ when session.Panel == PanelState.Closed || session.Hidden || View.PlacingCamera || ShowsResults || session.Tool == PanelInterface.Files
                || StripLayout.Of(session).IsNone || HasWordsPill(session) => None,
            _ when View.Sheet is SheetState.Compare && (session.Tool == PanelInterface.Picture || session.Tool == PanelInterface.Views)
                => Some<StripContent>(new StripContent.Looks()),
            _ when Run.InProgress => Some<StripContent>(new StripContent.Run()),
            _ when session.Tool == PanelInterface.Views => Some<StripContent>(new StripContent.Views()),
            _ when session.Tool != PanelInterface.Picture || Picture.Frame.IsNone => None,
            _ when View.Held<PictureTool.Stops>().IsSome => Some<StripContent>(new StripContent.Levels()),
            _ when View.ViewsStrip => Some<StripContent>(new StripContent.Views()),
            _ => Some(PictureStrip),
        };

    public PictureKind Shown(SessionView session)
        => StackFor(session).Match(Succ: stack => Shown(session, stack), Fail: static _ => new PictureKind.Plain());

    internal PictureKind Shown(SessionView session, EffectChain stack) {
        PictureKind graded = new PictureKind.Graded(stack);
        return session switch {
            _ when View.Plain => new PictureKind.Plain(),
            _ when session.Hidden || View.CornerHeld || Walking => graded,
            _ when session.Tool == PanelInterface.Views => Run.Findings.Found.Filter(static finding => finding.Asset.IsSome)
                .Bind(static finding => finding.Objects).Distinct().Strict() switch {
                { IsEmpty: true } => graded,
                    var missing => new PictureKind.Isolated(stack, new CoverageSource.Objects(missing), DimOutside: false, s_missing,
                        Some(new OverlayHatch(new SignalLight(Picture.Working.Linear(s_missing), Transfer.Gamma.Srgb.Encode), 9f, 0.62f) {
                            Duty = Fraction.Clamped(0.2f),
                            FilterWidth = 1f,
                        })),
                },
            _ when session.Tool == PanelInterface.Picture => View.Tool.Fold(graded, (_, tool) => tool switch {
                PictureTool.Stops => new PictureKind.Stops(stack, s_outline),
                PictureTool.Compare compare when CanCompare(compare.Against)
                    && (compare.By is not FrameKey.Distance || Picture.Frame.Exists(static frame => frame.DepthRange.IsSome))
                    => new PictureKind.Keyed(stack, compare.By, compare.Against),
                PictureTool.Part part when part.By != PartBy.Distance => new PictureKind.Isolated(stack,
                    stack.Find(part.Effect).Map(static effect => effect.Where).IfNone(Coverage.Whole), DimOutside: true, s_outline),
                PictureTool.Changes => new PictureKind.Isolated(stack, new CoverageSource.Objects(toSeq(Picture.Changes.Objects.Keys)), DimOutside: false, s_outline),
                PictureTool.Layers { Channel: var channel } => channel.Filter(source => Picture.Frame.Exists(frame => frame.Channels.Exists(held => held == source)))
                    .Map<PictureKind>(static source => new PictureKind.Channel(source)).IfNone(graded),
                PictureTool.Light or PictureTool.Strip or PictureTool.Compare or PictureTool.Frame or PictureTool.Part or PictureTool.Vary or PictureTool.HuePick => graded,
            }),
            _ => graded,
        };
    }

    internal bool CanCompare(CompareSide side)
        => side switch {
            CompareSide.Plain => Picture.Frame.IsSome,
            CompareSide.Prior => Picture.RegisteredPrevious.IsSome,
            CompareSide.Look look => Picture.Frame.IsSome && Looks.FindStack(look.Id).IsSome,
            CompareSide.Model model => Picture.LiveViewport == Some(model.Viewport),
            CompareSide.Channel channel => Picture.Frame.Exists(frame => frame.Channels.Exists(held => held == channel.Source)),
        };

    public Fin<EffectChain> StackFor(SessionView session)
        => View.Plain || session.Tool == PanelInterface.Picture ? EffectiveStack
            : View.PinnedGrade.Filter(_ => View.PinnedPrints.Find(View.Moment).Exists(print => View.Entry == Some(print.Entry)))
                .Match(Some: Fin.Succ, None: () => ViewStack);

    // --- [EDITS]

    public Workspace Tooled(Option<PictureTool> tool)
        => this with {
            View = View with {
                Tool = tool,
                ViewportComparison = None,
                Preview = None,
                ScopeColumn = None,
                Region = tool.Fold(View.Region, (area, active) => active is PictureTool.Frame frame && View.Held<PictureTool.Frame>().ForAll(held => held.Ratio is FrameRatio.Whole || held.Ratio.Aspect != frame.Ratio.Aspect)
                    ? frame.Ratio is FrameRatio.Crop ? area : frame.Ratio.Area(Picture.Frame.Map(static graded => graded.Camera.Pixels).IfNone(Size.Empty))
                    : area),
            },
        };

    internal static Property<Workspace, T> Control<T>(Guid id, Key setting, string name, Scale scale,
        Func<Effect, Option<T>> read, Func<Effect, T, Fin<Effect>> write) where T : notnull
        => new(setting.Under(PanelInterface.KeyOf(id)), name, workspace => workspace.Stack.Find(id).Bind(read)) {
            Write = Some<Func<Workspace, T, Fin<Workspace>>>((workspace, value) => workspace.Edited(id, effect => write(effect, value))),
            Domain = _ => new Domain<T>.Measured(scale),
        };

    public Fin<Workspace> Edited(Guid effect, Func<Effect, Fin<Effect>> edit)
        => Stack.Find(effect).ToFin(Fault.Of(FinishingReason.Missing, effect)).Bind(edit)
            .Bind(next => Stack.Applied(new EffectEdit.Replace(next))).Map(stack => this with { Stack = stack });

    public Option<IO<Unit>> Cancelled(SessionView session, Option<IO<Unit>> unhide, Func<Func<WorkspaceView, WorkspaceView>, IO<Unit>> writeView)
        => View switch {
            _ when session.Hidden => unhide,
            { Naming.IsSome: true } => Some(writeView(static view => view with { Naming = None })),
            { CameraPlayback.IsSome: true } => Some(CameraNavigation.Stop(Document)),
            { CameraFrame.IsSome: true } => Some(writeView(static view => view with { CameraFrame = None })),
            { OutputProof.IsSome: true } when session.Tool == PanelInterface.Files => Some(OutputProof.Cancel(Document) >> OutputProof.Back(writeView)),
            { ViewportComparison.IsSome: true } => Some(writeView(static view => view with { ViewportComparison = view.ViewportComparison.Bind(static held => held.Back) })),
            { SceneLight.IsSome: true } when session.Tool == PanelInterface.Render => Some(SceneLighting.Focus(Document, None)),
            { Preview: var proof } when proof.Exists(static current => current is PicturePreview.Layer) => Some(writeView(static view => view with { Preview = None })),
            _ when View.Held<PictureTool.Layers>().Exists(static tool => tool.Channel.IsSome) => Some(writeView(static view => view with {
                Tool = view.Held<PictureTool.Layers>().Map<PictureTool>(static tool => tool with { Channel = None }),
            })),
            { Tool.IsSome: true } => Some(writeView(static view => view with { Tool = None, Preview = None, ScopeColumn = None })),
            _ when ShowingModel && session.Tool == PanelInterface.Picture => Some(writeView(static view => view with { ModelReference = None })),
            _ when Walking => Some(Picture.Approach(Document)),
            _ when ShowsSheet => Some(writeView(view => (this with { View = view }).CloseSheet().View)),
            { Open.IsEmpty: false } => Some(writeView(static view => view with { Open = view.Open.Take(view.Open.Count - 1) })),
            _ => None,
        };

    internal IO<Unit> Apply(EffectEdit edit)
        => StackEffect.Of<GradeEffect>(Document).Write(new Commit<EffectChain>(Wording.Undo(edit,
            Stack, Document, RhinoQuantities.Of(Document)), stack => stack.Applied(edit)));

    public Fin<IO<Unit>> Taking(Seq<FilePath> files) => files.Traverse(Took).As().Map(static takes => takes.MapM(static take => take).Map(unit));

    private Fin<IO<Unit>> Took(FilePath file)
        => file.Extension.Exists(static extension => CodecKind.TryGet(extension.Name, out CodecKind? kind) && kind == CodecKind.Json)
            ? LookLibrary.Import(Document, file)
            : Attached(new FileSetting(file)).ToFin(Fault.Of(SkiaReason.Unfit, file)).Map(Apply);

    private Option<EffectEdit> Attached(EffectReader<Option<Effect>> file)
        => LastOpen.Bind(effect => effect.Read(file)).Map(static EffectEdit (effect) => new EffectEdit.Replace(effect))
           || EffectCatalog.Standard.Kinds.Filter(static kind => kind is EffectKind<ColorMatch> or EffectKind<ColorLut>)
               .Rev().Choose(kind => kind.First.Read(file)).Head
               .Map(static EffectEdit (effect) => new EffectEdit.Insert(effect with { Id = Guid.CreateVersion7() }));

    // --- [SOURCES]

    internal static IO<Unit> Write(RhinoDoc doc, Func<WorkspaceView, WorkspaceView> change) => ViewOf(doc).Write(new Commit<WorkspaceView>("", view => change(view)));

    internal static IO<T> PickingCamera<T>(RhinoDoc doc, IO<T> pick)
        => (Scopes.Acquired(ViewOf(doc).Write(new Commit<WorkspaceView>("", view =>
                Fault.Unless(!view.PlacingCamera, RhinoReason.Taken, doc).Map(_ => view with { PlacingCamera = true }))),
            _ => Write(doc, static view => view with { PlacingCamera = false })) >> pick).Bracket();

    internal static StateSource<WorkspaceView> ViewOf(RhinoDoc doc)
        => s_views.GetValue(doc, static _ => StateSource.Held(new WorkspaceView()));

    public static StateSource<Workspace> Of(RhinoDoc doc) {
        StateSource<WorkspaceView> view = ViewOf(doc);
        StateReading<LookLibrary> looks = LookLibrary.Of(doc);
        StateReading<RunReading> run = QueueRun.Reading.State(doc);
        StateSource<DeliveryReading> delivery = DeliveryReading.Of(doc);
        StateSource<(DocumentGrade Grade, ViewList Queue, WorkspaceView View)> editable = StateSource.Join(
            DocumentGrade.Of(doc), ViewList.Of(doc), view, static (grade, queue, shown) => (grade, queue, shown), static parts => parts);
        StateReading<(LookLibrary Looks, RunReading Run)> checks = new(
            from library in looks.Read
            from current in run.Read
            select (library, current), Source.merge(looks.Changed, run.Changed));
        StateSource<Workspace> state = StateSource.Join(
            StateSource.Join(editable, checks, static (editable, checks) => (editable.Grade, editable.Queue, editable.View, checks.Looks, checks.Run),
                static current => (current.Grade, current.Queue, current.View)),
            PictureReading.Of(doc, view),
            (held, picture) => new Workspace(doc, held.Grade.Stack, held.Grade.ActiveLook, held.Looks,
                held.Queue, held.Run, DeliveryReading.Idle, picture, held.View),
            static workspace => (new DocumentGrade(workspace.Stack, workspace.ActiveLook), workspace.Queue, workspace.View, workspace.Looks, workspace.Run));
        state = StateSource.Join(state, new StateReading<DeliveryReading>(delivery.Read.Map(static states => states.Head.IfNone(DeliveryReading.Idle)), delivery.Changed),
            static (workspace, current) => workspace with { Delivery = current }, static workspace => workspace);
        return state.Displayed(PictureCache.Of(doc).Standing);
    }

    internal static IO<Workspace> Read(RhinoDoc doc)
        => Of(doc).Read.Bind(static found => IO.lift(found.Head.ToFin(Fault.Of(FinishingReason.Missing, nameof(Workspace)))));

    internal static StateSource<Workspace> Mounted(RhinoDoc doc) {
        StateSource<Workspace> state = StateSource.Join(Of(doc), Lights.State(doc),
            static (workspace, lights) => workspace with { SceneLights = lights }, static workspace => (workspace with { SceneLights = [] }, workspace.SceneLights));
        return state.Displayed(DeliveryReading.Displayed) with {
            Changed = Source.merge(state.Changed, DeliveryReading.Changed(doc)),
        };
    }
}

file sealed record FileSetting(FilePath File) : EffectReader<Option<Effect>> {
    public override Option<Effect> Read<T>(Effect<T> effect)
        => Property.Derived<T>()
            .Choose(property => property switch {
                Property<T, Option<string>> path when path.Domain(effect.State) is Domain<Option<string>>.File { Rules.Kinds: var kinds }
                    && kinds.Exists(kind => new FileTypeRow(None, kind.Name, kind.Extensions.Choose(static value => FileExtension.From(value).ToOption())).Accepts(File))
                    => path.Written(effect.State, Some(File.To())).ToOption(),
                _ => None,
            })
            .Head
            .Map(Effect (state) => effect with { State = state });
}
