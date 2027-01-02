using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Grading.Masks;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render;
using Rasm.Skia;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Wacton.Unicolour;

namespace Darkroom;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WorkspaceView {
    internal Option<Guid> SceneLight { get; init; }
    public Seq<Guid> Open { get; init; }
    public bool ViewsStrip { get; init; }
    public bool ShowViewport { get; init; }
    public Option<Guid> ModelReference { get; init; }
    public Seq<StyleVariation> StyleVariations { get; init; }
    public Option<PictureTool> Tool { get; init; }
    public UnitPoint Spot { get; init; } = UnitPoint.Center;
    public Option<PicturePreview> Preview { get; init; }
    internal Option<Guid> SeenRun { get; init; }
    public Option<Look.Stack> Naming { get; init; }
    public bool CornerHeld { get; init; }
    public bool PlacingCamera { get; init; }
    public bool Plain { get; init; }
    public bool Loupe { get; init; }
    public Option<UnitRect> Region { get; init; }
    public HashSet<Guid> LeftOut { get; init; }
    internal Option<Guid> DeliveryRun { get; init; }
    public ScopeKind Scope { get; init; } = ScopeKind.Histogram;
    public Option<Guid> Entry { get; init; }
    internal bool AtFrame { get; init; }
    internal CameraLoop CameraLoop { get; init; }
    internal double CameraSpeed { get; init; } = 1d;
    internal bool CameraFields { get; init; } = true;
    internal Option<(Guid Entry, bool Target)> PlanPath { get; init; }
    internal Option<CameraPlayback> CameraPlayback { get; init; }
    public int Moment { get; init; }
    internal Option<(HashMap<int, KeptGeneration> Prints, Option<EffectChain> Grade)> Pinned { get; init; }
    public Option<OutputProof> OutputProof { get; init; }
    public Option<Guid> DismissedStop { get; init; }
    public Option<RenderSize> Size { get; init; }

    public Option<ViewportComparison> ViewportComparison {
        get => Held<PictureTool.Styles>().Map(static styles => styles.Comparison);
        init => Tool = value.Map<PictureTool>(static comparison => new PictureTool.Styles(comparison)) || Tool.Filter(static tool => tool is not PictureTool.Styles);
    }

    internal Option<(Guid Entry, int Frame)> CameraFrame => Entry.Filter(_ => AtFrame).Map(entry => (entry, Moment));
    internal bool AcceptsPreview => Tool.ForAll(static tool => tool is PictureTool.Layers { Channel.IsNone: true });
    internal Option<PicturePreview> Proof => Preview.Filter(_ => AcceptsPreview);

    internal Option<CompareSide.Model> ComparedModel => Held<PictureTool.Compare>()
        .Bind(static compare => compare.Against is CompareSide.Model model ? Some(model) : None);

    internal EffectChain DisplayGrade(EffectChain stack)
        => Plain ? EffectChain.Empty : Proof.Map(preview => preview.Applied(stack)).IfNone(stack);

    internal WorkspaceView At(Guid entry, int moment, bool atFrame)
        => this with { Entry = Some(entry), Moment = moment, AtFrame = atFrame, Pinned = Pinned.Filter(_ => Entry == Some(entry)) };

    public Option<TTool> Held<TTool>() where TTool : PictureTool => Tool.Bind(static tool => tool is TTool held ? Some(held) : None);

    public WorkspaceView Kept(HashSet<Guid> ready, Seq<QueuedRender> prints)
        => this with { LeftOut = LeftOut.Except(ready).Union(toHashSet(prints.Filter(print => !print.Active && ready.Contains(print.Id)).Map(static print => print.Id))) };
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

internal sealed record Workspace(
    RhinoDoc Document, DocumentGrade Grade, LookLibrary Looks, ViewList Queue,
    RunReading Run, DeliveryReading Delivery, PictureReading Picture, WorkspaceView View) {
    private static readonly ConditionalWeakTable<RhinoDoc, StateSource<WorkspaceView>> s_views = [];
    private static readonly Unicolour s_outline = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private static readonly Unicolour s_missing = new(ColourSpace.Rgb, 1d, 0.22d, 0.12d);

    internal Seq<LightState> SceneLights { get; init; }
    internal Option<(Size Pixels, PrintResolution Resolution, Seq<UnitRect> Guides)> Framing { get; init; }

    // --- [READINGS]

    internal Option<QueuedRender> Own => Chosen.Filter(static entry => entry.Graded);

    internal DocumentGrade Worked {
        get => Grade.For(Chosen, Looks);
        init => (Grade, Queue) = Own.Match(
            Some: entry => (Grade, Queue.Replaced(entry.Regraded(value, Looks, Grade.Stack))),
            None: () => (value, Queue));
    }

    public EffectChain Stack { get => Worked.Stack; init => Worked = Worked with { Stack = value }; }
    public Option<Guid> ActiveLook => Worked.ActiveLook;
    public Option<Effect> LastOpen => View.Open.Rev().Choose(Stack.Find).Head;
    public Option<Look.Stack> BaseLook => Looks.LookOf(Worked);
    public bool LookChanged => BaseLook.Exists(look => !look.Matches(Stack));
    internal Option<Guid> WornLook => BaseLook.Filter(_ => !LookChanged).Map(static look => look.Id);
    public EffectChain EffectiveStack => View.DisplayGrade(Stack);

    public Fin<EffectChain> ViewStack => Chosen.Match(
        Some: entry => entry.Stack(Looks, Grade.Stack),
        None: () => Grade.Stack);

    public Option<QueuedRender> Chosen => View.Entry.Bind(Queue.Find);

    public QueuedRender Now
        => View.Region.Fold(Chosen.IfNone(() => View.Size.Fold(Queue.Draft(RenderView.Active), static (draft, size) => draft with { Size = size })),
            static (entry, area) => entry with { Region = Some<RenderRegion>(new RenderRegion.Share(area)) });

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

    public bool ShowsResults
        => !Run.InProgress && (View.Held<PictureTool.Results>().IsSome
            || (View.Held<PictureTool.Sheet>().IsNone && Run.Work.Exists(work => work.Finished && Some(work.Id) != View.SeenRun)));

    public bool ShowsSheet => View.Held<PictureTool.Sheet>().IsSome || ShowsResults;

    public Seq<QueuedRender> Prints => Queue.Entries.Filter(entry => Run.Kept.ContainsKey(entry.Id) && Run.Skipped(entry.Id).IsNone);
    public Seq<QueuedRender> FinishedPrints => Run.Work.IsSome ? Run.Entries.Filter(entry => Run.HasKept(entry.Id)).Strict() : Prints;
    public Seq<QueuedRender> Proofs => Run.Work.IsSome ? Run.Entries : Prints;
    public bool UsesRunPrints => ShowsResults || View.DeliveryRun.IsSome;

    public Seq<QueuedRender> Deliverable => (UsesRunPrints
        ? ShowsResults || View.DeliveryRun == Run.Work.Map(static work => work.Id) ? FinishedPrints : [] : Prints)
        .Filter(entry => !View.LeftOut.Contains(entry.Id));

    public StripSource PictureStrip
        => LastOpen.Bind(static effect => effect.Kind.Strength.Map<StripSource>(member => new StripSource.Strengths(effect.Id, member.Key)))
            .IfNone(static () => new StripSource.Looks());

    public string LookHeading(CultureInfo culture)
        => BaseLook.Map(look => look.DisplayName(culture)).IfNone(() => Wording.Write(culture, ActiveLook.IsSome
            ? "Views.UnavailableLook" : Stack == EffectChain.Empty || Stack == EffectCatalog.Standard.Initial ? "Light.AsRendered" : "Strip.Edits"));

    public string OwnerName(Guid id) => Wording.OwnerName(Document, id).IfNone(() => id.ToString("D", CultureInfo.InvariantCulture));

    public bool HasWordsPill(SessionView session)
        => !ShowsSheet && !Run.InProgress
            && (View.ViewportComparison.IsSome || Walking || StoppedBanner || Picture.Active.IsSome || (session.Tool == PanelInterface.Picture && View.Tool.Exists(static tool =>
                tool is PictureTool.Strip or PictureTool.Part or PictureTool.Vary or PictureTool.HuePick or PictureTool.Compare or PictureTool.Frame or PictureTool.Changes)));

    internal bool ShowsModel(SessionView session)
        => session.Tool == PanelInterface.Views ? View.ShowViewport
            : session.Tool == PanelInterface.Picture && ShowingModel && View.Proof.IsNone
                && View.Tool.ForAll(static tool => tool is PictureTool.Styles or PictureTool.Sheet or PictureTool.Results);

    public Option<StripContent> Strip(SessionView session)
        => session switch {
            _ when session.Panel == PanelState.Closed || session.Hidden || View.PlacingCamera || ShowsResults || session.Tool == PanelInterface.Files
                || StripLayout.Of(session).IsNone || HasWordsPill(session) => None,
            _ when View.Held<PictureTool.Sheet>().IsSome && (session.Tool == PanelInterface.Picture || session.Tool == PanelInterface.Views)
                => Some<StripContent>(new StripContent.Bands(new StripSource.Looks())),
            _ when Run.InProgress => Some<StripContent>(new StripContent.Run()),
            _ when session.Tool == PanelInterface.Views => Some<StripContent>(new StripContent.Views()),
            _ when session.Tool != PanelInterface.Picture || Picture.Frame.IsNone => None,
            _ when View.Held<PictureTool.Stops>().IsSome => Some<StripContent>(new StripContent.Levels()),
            _ when View.ViewsStrip => Some<StripContent>(new StripContent.Views()),
            _ => Some<StripContent>(new StripContent.Bands(PictureStrip)),
        };

    public PictureKind Shown(SessionView session)
        => StackFor(session).Match(Succ: stack => Shown(session, stack), Fail: static _ => new PictureKind.Graded(EffectChain.Empty));

    internal PictureKind Shown(SessionView session, EffectChain stack) {
        PictureKind graded = new PictureKind.Graded(stack);
        return session switch {
            _ when View.Plain => new PictureKind.Graded(EffectChain.Empty),
            _ when session.Hidden || View.CornerHeld || Walking => graded,
            _ when session.Tool == PanelInterface.Views => Run.Findings.Filter(static finding => finding.Asset.IsSome)
                .Bind(static finding => finding.Objects).Distinct().Strict() switch {
                { IsEmpty: true } => graded,
                    var missing => new PictureKind.Isolated(stack, new CoverageSource.Objects(missing), DimOutside: false, s_missing,
                        Some(new OverlayHatch(new SignalLight(Picture.Working.Linear(s_missing), ColorEncoding.Srgb.Encode), PictureKind.Isolated.Boundary, 9f, 0.62f) {
                            Duty = Fraction.Clamped(0.2f),
                            FilterWidth = 1f,
                        })),
                },
            _ when session.Tool == PanelInterface.Picture => View.Tool.Fold(graded, (_, tool) => tool switch {
                PictureTool.Stops => new PictureKind.Stops(stack),
                PictureTool.Compare compare when CanCompare(compare.Against)
                    && (compare.By is not FrameKey.Distance || Picture.Frame.Exists(static frame => frame.DepthRange.IsSome))
                    => new PictureKind.Keyed(stack, compare.By, compare.Against),
                PictureTool.Part part => stack.Find(part.Effect).Map(effect => MaskTool.Shown(this, stack, part, effect.Where)).IfNone(graded),
                PictureTool.Changes => new PictureKind.Isolated(stack, new CoverageSource.Objects(toSeq(Picture.Changes.Objects.Keys)), DimOutside: false, s_outline),
                PictureTool.Layers { Channel: var channel } => channel.Filter(source => Picture.Frame.Exists(frame => frame.Channels.Exists(held => held == source)))
                    .Map<PictureKind>(static source => new PictureKind.Channel(source)).IfNone(graded),
                PictureTool.Light or PictureTool.Strip or PictureTool.Compare or PictureTool.Frame or PictureTool.Vary or PictureTool.HuePick
                    or PictureTool.Styles or PictureTool.Sheet or PictureTool.Results => graded,
            }),
            _ => graded,
        };
    }

    internal bool CanCompare(CompareSide side)
        => side switch {
            CompareSide.Plain => Picture.Frame.IsSome,
            CompareSide.Prior => Picture.RegisteredPrevious.IsSome,
            CompareSide.Look look => Picture.Frame.IsSome && Looks.FindStack(look.Id).IsSome,
            CompareSide.Model model => Picture.Viewer.Exists(viewer => viewer.Viewport == model.Viewport),
            CompareSide.Channel channel => Picture.Frame.Exists(frame => frame.Channels.Exists(held => held == channel.Source)),
        };

    public Fin<EffectChain> StackFor(SessionView session)
        => View.Plain ? EffectChain.Empty
            : session.Tool == PanelInterface.Picture ? ViewStack.Map(View.DisplayGrade)
            : View.Pinned.Filter(held => held.Prints.Find(View.Moment).Exists(print => View.Entry == Some(print.Entry))).Bind(static held => held.Grade)
                .Match(Some: Fin.Succ, None: () => ViewStack);

    // --- [EDITS]

    public Workspace Tooled(Option<PictureTool> tool)
        => this with {
            View = View with {
                Tool = tool,
                SeenRun = ShowsResults ? Run.Work.Map(static work => work.Id) : View.SeenRun,
                Preview = None,
                Region = tool.Fold(View.Region, (area, active) => active is PictureTool.Frame frame && View.Held<PictureTool.Frame>().ForAll(held => held.Ratio is FrameRatio.Whole || held.Ratio.Aspect != frame.Ratio.Aspect)
                    ? frame.Ratio is FrameRatio.Crop ? area : frame.Ratio.Area(Picture.Frame.Map(static graded => graded.Camera.Pixels).IfNone(Size.Empty))
                    : area),
            },
        };

    internal Workspace Toggled<TTool>(TTool tool) where TTool : PictureTool => Tooled(View.Held<TTool>().IsSome ? None : Some<PictureTool>(tool));
    public Workspace CloseSheet() => ShowsSheet ? Tooled(View.Tool.Filter(static tool => tool is not (PictureTool.Sheet or PictureTool.Results))) : this;
    internal Workspace Everywhere() => ShowsSheet ? CloseSheet() : Tooled(Some<PictureTool>(new PictureTool.Sheet()));

    public Fin<Workspace> Edited(Guid effect, Func<Effect, Fin<Effect>> edit)
        => Stack.Find(effect).ToFin(Fault.Of(FinishingReason.Missing, effect)).Bind(edit)
            .Bind(next => Stack.Applied(new EffectEdit.Replace(next))).Map(stack => this with { Stack = stack });

    public Option<IO<Unit>> Cancelled(SessionView session, Option<IO<Unit>> unhide, Func<Func<WorkspaceView, WorkspaceView>, IO<Unit>> writeView)
        => View switch {
            _ when session.Hidden => unhide,
            { Naming.IsSome: true } => Some(writeView(static view => view with { Naming = None })),
            { CameraPlayback.IsSome: true } => Some(CameraNavigation.Stop(Document)),
            { CameraFrame.IsSome: true } => Some(writeView(static view => view with { AtFrame = false })),
            _ when ShowsSheet => Some(writeView(view => (this with { View = view }).CloseSheet().View)),
            { OutputProof.IsSome: true } when session.Tool == PanelInterface.Files => Some(OutputProof.Cancel(Document) >> OutputProof.Back(writeView)),
            { ViewportComparison.IsSome: true } => Some(writeView(static view => view with { ViewportComparison = view.ViewportComparison.Bind(static held => held.Back) })),
            { SceneLight.IsSome: true } when session.Tool == PanelInterface.Render => Some(SceneLighting.Focus(Document, None)),
            { Preview: var proof } when proof.Exists(static current => current is PicturePreview.Layer) => Some(writeView(static view => view with { Preview = None })),
            _ when View.Held<PictureTool.Layers>().Exists(static tool => tool.Channel.IsSome) => Some(writeView(static view => view with {
                Tool = view.Held<PictureTool.Layers>().Map<PictureTool>(static tool => tool with { Channel = None }),
            })),
            { Tool.IsSome: true } => Some(writeView(view => (this with { View = view }).Tooled(None).View)),
            _ when ShowingModel && session.Tool == PanelInterface.Picture => Some(writeView(static view => view with { ModelReference = None })),
            _ when Walking => Some(Picture.Approach(Document)),
            { Open.IsEmpty: false } => Some(writeView(static view => view with { Open = view.Open.Take(view.Open.Count - 1) })),
            _ => None,
        };

    internal IO<Unit> Apply(EffectEdit edit)
        => DocumentGrade.Edit(Document, Wording.Undo(edit, Stack, Document, RhinoQuantities.Of(Document)),
            held => held.Stack.Applied(edit).Map(stack => held with { Stack = stack }));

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
            (held, picture) => new Workspace(doc, held.Grade, held.Looks,
                held.Queue, held.Run, DeliveryReading.Idle, picture, held.View),
            static workspace => (workspace.Grade, workspace.Queue, workspace.View, workspace.Looks, workspace.Run));
        state = StateSource.Join(state, new StateReading<DeliveryReading>(delivery.Read.Map(static states => states.Head.IfNone(DeliveryReading.Idle)), Source.merge(delivery.Changed, SolvedMatter.Changed.Feed)),
            static (workspace, current) => workspace with { Delivery = current }, static workspace => workspace);
        return state.Displayed(PictureCache.Of(doc).Standing);
    }

    internal static StateSource<Workspace> Mounted(RhinoDoc doc) {
        StateSource<Workspace> state = StateSource.Join(Of(doc), SceneLighting.State(doc),
            static (workspace, lights) => workspace with { SceneLights = lights }, static workspace => (workspace with { SceneLights = [] }, workspace.SceneLights));
        return state.Displayed(Framed).Displayed(DeliveryReading.Displayed) with {
            Changed = Source.merge(state.Changed, DeliveryReading.Changed(doc)),
        };
    }

    private static IO<Workspace> Framed(Workspace workspace)
        => (from tool in workspace.View.Held<PictureTool.Frame>()
            from frame in workspace.Picture.Frame
            select RenderSettingsSource.Read(workspace.Document, settings => IO.lift(() => {
                using SafeFrame safe = settings.SafeFrame;
                QueuedRender entry = workspace.Now;
                Size view = workspace.Picture.LiveCamera.Map(static camera => camera.Pixels).IfNone(frame.Camera.Pixels);
                Size pixels = entry.Size.Pixels.IfNone(() => entry.Region.Map(region => region.Of(view, safe).Map(static area => area.Size).IfFail(view)).IfNone(view));
                return workspace with {
                    Framing = Some((pixels, entry.Print.IfNone(() => PrintResolution.Of(settings)), tool.SafeFrames ? Guides(safe, frame.Camera.Pixels) : Seq<UnitRect>())),
                };
            }))).IfNone(() => IO.pure(workspace));

    private static Seq<UnitRect> Guides(SafeFrame configured, Size pixels) {
        using SafeFrame safe = new(configured) { Enabled = true, ActionFrameOn = true, TitleFrameOn = true };
        return PixelExtent.Validated(pixels.Width, pixels.Height).ToOption().ToSeq().Bind(extent => Seq(RenderRegion.ActionFrame, RenderRegion.TitleFrame)
            .Choose(region => region.Of(pixels, safe).ToOption()).Map(extent.Area)).Strict();
    }

    internal static IO<Workspace> Read(RhinoDoc doc)
        => Of(doc).Read.Bind(static found => IO.lift(found.Head.ToFin(Fault.Of(FinishingReason.Missing, nameof(Workspace)))));

    internal static StateSource<WorkspaceView> ViewOf(RhinoDoc doc)
        => s_views.GetValue(doc, static _ => StateSource.Held(new WorkspaceView()));

    internal static IO<Unit> Write(RhinoDoc doc, Func<WorkspaceView, WorkspaceView> change) => ViewOf(doc).Write(new Commit<WorkspaceView>("", view => change(view)));
    internal IO<Unit> Write(Func<Workspace, Workspace> change) => Write(Document, view => change(this with { View = view }).View);

    internal static IO<T> PickingCamera<T>(RhinoDoc doc, IO<T> pick)
        => (Scopes.Acquired(ViewOf(doc).Write(new Commit<WorkspaceView>("", view =>
                Fault.Unless(!view.PlacingCamera, RhinoReason.Taken, doc).Map(_ => view with { PlacingCamera = true }))),
            _ => Write(doc, static view => view with { PlacingCamera = false })) >> pick).Bracket();
}
