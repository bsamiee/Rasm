using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Mounting;
using Rhino;
using Rhino.Display;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record LookDraft(string Name, LookPlace Place) {
    public static LookDraft Suggested(DarkroomState room) {
        CultureInfo culture = LocalText.Culture;
        (double Weight, string Change) Difference(Effect effect, Effect previous)
            => (effect, previous) switch {
                (Effect<WhiteBalance> next, Effect<WhiteBalance> prior) => (double.Abs(double.Log2(next.State.White.Cct / prior.State.White.Cct)),
                    DarkroomWords.Write(culture, next.State.White.Cct > prior.State.White.Cct ? "Look.Cooler" : "Look.Warmer")),
                (Effect<SceneExposure> next, Effect<SceneExposure> prior) => (double.Abs(next.State.Stops - prior.State.Stops),
                    DarkroomWords.Write(culture, next.State.Stops > prior.State.Stops ? "Look.Lighter" : "Look.Darker")),
                _ => (double.Abs(effect.Mix - previous.Mix), effect.Kind.Name),
            };

        return room.BaseLook.Match(
            Some: look => new LookDraft(toSeq(room.Stack.Effects.Choose(effect => look.Effects.Find(effect.Id).Filter(previous => previous != effect)
                    .Map(previous => Difference(effect, previous)))
                .OrderByDescending(static item => item.Weight)).Head
                .Map(item => DarkroomWords.Write(culture, "Look.Changed", ("look", look.Name), ("change", item.Change))).IfNone(look.Name),
                look.Place.Writable ? look.Place : LookPlace.Document),
            None: () => new LookDraft(DarkroomWords.Write(culture, "Look.New"), LookPlace.Document));
    }
}

internal sealed record DarkroomView {
    public Seq<Guid> Open { get; init; }
    public bool ViewsStrip { get; init; }
    public bool ShowViewport { get; init; }
    public Option<ViewportComparison> ViewportComparison { get; init; }
    public Option<PictureTool> Tool { get; init; }
    public UnitPoint Spot { get; init; } = UnitPoint.Center;
    public Option<PicturePreview> Preview { get; init; }
    public WallState Wall { get; init; } = new WallState.Closed(None);
    public Option<LookDraft> Naming { get; init; }
    public bool CornerHeld { get; init; }
    public bool PlacingCamera { get; init; }
    public bool Plain { get; init; }
    public bool Loupe { get; init; }
    public Option<UnitRect> Region { get; init; }
    public HashSet<Guid> LeftOut { get; init; }
    public ScopeKind Scope { get; init; } = ScopeKind.Histogram;
    public Option<float> Probe { get; init; }
    public HashSet<Key> Visible { get; init; }
    public Option<Guid> Entry { get; init; }
    public int Moment { get; init; }
    public Option<FilePath> Inspecting { get; init; }
    public Option<Guid> DismissedStop { get; init; }
    public Option<RenderSize> Size { get; init; }

    internal bool AcceptsPreview => ViewportComparison.IsNone && Tool.ForAll(static tool => tool is PictureTool.Layers);
    internal Option<PicturePreview> Proof => Preview.Filter(_ => AcceptsPreview);
    internal Option<Guid> DisplayMode => Held<PictureTool.Compare>().Bind(static compare => compare.Against is CompareSide.Model model ? Some(model.Mode) : None);

    internal EffectChain DisplayGrade(EffectChain stack, LookLibrary looks)
        => Plain ? EffectChain.Empty : Proof.Map(preview => preview switch {
            PicturePreview.Look look => looks.Resolve(Some(look.Id), stack),
            PicturePreview.Chain chain => chain.Stack,
        }).IfNone(stack);

    public Option<TTool> Held<TTool>() where TTool : PictureTool => Tool.Bind(static tool => tool is TTool held ? Some(held) : None);

    public DarkroomView Kept(HashSet<Guid> ready, Seq<QueuedRender> prints)
        => this with { LeftOut = LeftOut.Except(ready).Union(toHashSet(prints.Filter(print => !print.Active && ready.Contains(print.Id)).Map(static print => print.Id))) };
}

internal sealed record DarkroomState(
    RhinoDoc Document, EffectChain Stack, Option<Guid> ActiveLook, LookLibrary Looks, RenderQueue Queue,
    RunReading Run, DeliveryReading Delivery, PictureReading Picture, DarkroomView View) {
    private static readonly ConditionalWeakTable<RhinoDoc, StateSource<DarkroomView>> s_views = [];
    private static readonly Unicolour s_outline = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private static readonly Unicolour s_missing = new(ColourSpace.Rgb, 1d, 0.22d, 0.12d);

    // --- [READINGS]

    public Option<Effect> LastOpen => View.Open.Rev().Choose(Stack.Find).Head;
    public Option<Looks.Look.Stack> BaseLook => ActiveLook.Bind(id => Looks.Stacks.Find(look => look.Id == id)) || Looks.Matching(Stack);
    public bool LookChanged => BaseLook.Exists(look => !look.On(Stack).ToOption().Exists(held => held.Effects == Stack.Effects && held.Unread == Stack.Unread));

    public string OwnerName(Guid id) => DarkroomWords.OwnerName(Document, id).IfNone(() => id.ToString("D", CultureInfo.InvariantCulture));

    public EffectChain EffectiveStack => View.DisplayGrade(Stack, Looks);

    public EffectChain ViewStack => Chosen.Fold(Stack, (stack, entry) => entry.Stack(Looks, stack));

    public Option<QueuedRender> Chosen => View.Entry.Bind(id => Queue.Entries.Find(entry => entry.Id == id));

    public QueuedRender Now
        => View.Region.Fold(Chosen.IfNone(() => QueuedRender.Of(new RenderView.Active()) with { Size = View.Size.IfNone(Queue.DocumentSize) }),
            static (entry, area) => entry with { Region = new RenderRegion.Share(area) });

    public Option<SunWindow> Sun {
        get => Chosen.Bind(static entry => entry.Series).Bind(static series => series.Sun);
        init
            => Queue = Chosen.Match(
            Some: entry => Queue.Replaced(entry with { Series = entry.Series.Map(series => value.Fold(series, static (held, window) => held.Sunned(window))) }), None: Queue);
    }

    public bool Walking => Picture.Tolerance.Exists(Picture.Walking);
    public bool RenderingPreview => !Run.Running && !Run.Paused && Picture.Active.IsSome;
    public bool CanRender => !Run.Running && Picture.Active.IsNone;
    public bool CanPreview => Picture.Frame.IsSome && Picture.Active.IsNone && !Walking && !Walled
        && !View.Plain && !View.CornerHeld && View.AcceptsPreview && View.Preview.IsNone;
    public bool StoppedBanner => Picture.Stopped.Exists(stopped => View.DismissedStop != Some(stopped.Id));
    public bool HasWordsPill(SessionView session)
        => !Walled && !Run.Running && !Run.Paused
            && (View.ViewportComparison.IsSome || Walking || StoppedBanner || Picture.Active.IsSome || (session.Tool == DarkroomInterface.Picture && View.Tool.Exists(static tool =>
                tool is PictureTool.Strip or PictureTool.Part or PictureTool.Vary or PictureTool.HuePick or PictureTool.Compare or PictureTool.Frame or PictureTool.Changes)));

    public bool MorningWall
        => View.Wall is WallState.Morning || (View.Wall is WallState.Closed
        && Run.Work.Exists(work => work.Status is WorkStatus.Completed && Some(work.Id) != View.Wall.Seen));

    public bool Walled => View.Wall is WallState.Every || MorningWall;

    public Seq<QueuedRender> Prints {
        get {
            HashSet<Guid> kept = toHashSet(Run.Kept);
            return Queue.Entries.Filter(entry => kept.Contains(entry.Id) && Run.TakeOf(entry.Id).ForAll(static take => take.SkippedAt.IsNone));
        }
    }

    public Seq<QueuedRender> Proofs {
        get {
            Seq<QueuedRender> batch = Run.Work.Map(static item => item.Data.Entries).IfNone([]);
            HashSet<Guid> shown = toHashSet(batch.Map(static entry => entry.Id));
            return batch + Prints.Filter(entry => !shown.Contains(entry.Id));
        }
    }

    public Seq<QueuedRender> Deliverable => Prints.Filter(entry => !View.LeftOut.Contains(entry.Id));

    public DarkroomState ShutWall() => this with { View = View with { Wall = new WallState.Closed(Run.Work.Map(static item => item.Id) || View.Wall.Seen), Preview = None } };

    public StripContent PictureStrip
        => LastOpen.Bind(static effect => effect.Kind.Strength.Map<StripContent>(member => new StripContent.Strengths(new StripSource.Strengths(effect.Id, member.Key))))
            .IfNone(static () => new StripContent.Looks());

    public Option<StripContent> Strip(SessionView session)
        => session switch {
            _ when session.Panel == PanelState.Closed || session.Hidden || View.PlacingCamera || MorningWall || session.Tool == DarkroomInterface.Files
                || StripLayout.Of(session).IsNone || HasWordsPill(session) => None,
            _ when View.Wall is WallState.Every && (session.Tool == DarkroomInterface.Picture || session.Tool == DarkroomInterface.Views)
                => Some<StripContent>(new StripContent.Looks()),
            _ when Run.Running || Run.Paused => Some<StripContent>(new StripContent.Night()),
            _ when session.Tool == DarkroomInterface.Views => Some<StripContent>(new StripContent.Views()),
            _ when session.Tool != DarkroomInterface.Picture || Picture.Frame.IsNone => None,
            _ when View.Held<PictureTool.Stops>().IsSome => Some<StripContent>(new StripContent.Levels()),
            _ when View.ViewsStrip => Some<StripContent>(new StripContent.Views()),
            _ => Some(PictureStrip),
        };

    public PictureKind Shown(SessionView session)
        => StackFor(session) switch {
            _ when View.Plain => new PictureKind.Plain(),
            var stack when session.Hidden || Walking => new PictureKind.Graded(stack),
            var stack when session.Tool == DarkroomInterface.Views => Run.Findings.Found.Filter(static finding => finding.Asset.IsSome)
                .Bind(static finding => finding.Objects).Distinct().Strict() switch {
                { IsEmpty: true } => new PictureKind.Graded(stack),
                    var missing => new PictureKind.Isolated(stack, new CoverageSource.Objects(missing), DimOutside: false, s_missing,
                        Some(new IsolationHatch(new SignalLight(Picture.Working.Linear(s_missing), Transfer.Gamma.Srgb.Encode), 9f, 0.62f) {
                            Geometry = HatchGeometry.Default with { Duty = Fraction.Clamped(0.2f), FilterWidth = 1f },
                        })),
                },
            var stack when session.Tool != DarkroomInterface.Picture => new PictureKind.Graded(stack),
            var stack => View.Tool.Map<PictureKind>(tool => tool switch {
                PictureTool.Stops => new PictureKind.Stops(stack, s_outline),
                PictureTool.Compare compare => new PictureKind.Keyed(stack, compare.By, compare.Against),
                PictureTool.Part part when part.By == PartBy.Distance => new PictureKind.Graded(stack),
                PictureTool.Part part => new PictureKind.Isolated(stack, stack.Find(part.Effect).Map(static effect
                    => effect.Where).IfNone(Coverage.Whole), DimOutside: true, s_outline),
                PictureTool.Changes => new PictureKind.Isolated(stack, new CoverageSource.Objects(toSeq(Picture.Changes.Objects.Keys)), DimOutside: false, s_outline),
                PictureTool.Layers or PictureTool.Light or PictureTool.Frame or PictureTool.Strip or PictureTool.Vary or PictureTool.HuePick => new PictureKind.Graded(stack),
            }).IfNone(() => new PictureKind.Graded(stack)),
        };

    public EffectChain StackFor(SessionView session) => View.Plain || session.Tool == DarkroomInterface.Picture ? EffectiveStack : ViewStack;

    // --- [EDITS]

    public DarkroomState Tooled(Option<PictureTool> tool)
        => this with {
            View = View with {
                Tool = tool,
                ViewportComparison = None,
                Preview = None,
                Region = tool.Fold(View.Region, (area, active) => active is PictureTool.Frame frame && View.Held<PictureTool.Frame>().ForAll(held => held.Ratio != frame.Ratio)
                    ? frame.Ratio.Area(Picture.Frame.Map(static graded => graded.Camera.Pixels).IfNone(Size.Empty))
                    : area),
            },
        };

    public Fin<DarkroomState> Edited(Guid effect, Func<Effect, Fin<Effect>> edit)
        => Stack.Find(effect).ToFin(Fault.Of(DarkroomReason.Missing, effect)).Bind(edit)
            .Bind(next => Stack.Applied(new EffectEdit.Replace(next))).Map(stack => this with { Stack = stack });

    public Option<IO<Unit>> Cancelled(SessionView session, Option<IO<Unit>> unhide, Func<Func<DarkroomView, DarkroomView>, IO<Unit>> writeView)
        => View switch {
            _ when session.Hidden => unhide,
            { Naming.IsSome: true } => Some(writeView(static view => view with { Naming = None })),
            { Inspecting.IsSome: true } => Some(FileRows.Close(Document, writeView)),
            { ViewportComparison.IsSome: true } => Some(writeView(static view => view with { ViewportComparison = None })),
            { Tool.IsSome: true } => Some(writeView(static view => view with { Tool = None, Preview = None })),
            _ when Walking => Some(Picture.Approach(Document)),
            _ when Walled => Some(writeView(view => (this with { View = view }).ShutWall().View)),
            { Open.IsEmpty: false } => Some(writeView(static view => view with { Open = view.Open.Take(view.Open.Count - 1) })),
            _ => None,
        };

    internal IO<Unit> Apply(EffectEdit edit)
        => StackEffect.Of<DarkroomEffect>(Document).Write(new Commit<EffectChain>(DarkroomWords.Undo(edit,
            Stack, Document, RhinoQuantities.Of(Document)), stack => stack.Applied(edit)));

    public Fin<IO<Unit>> Taking(Seq<FilePath> files) => files.Traverse(Took).As().Map(static takes => takes.MapM(static take => take).Map(unit));

    private Fin<IO<Unit>> Took(FilePath file)
        => file.Extension.Exists(static extension => CodecKind.TryGet(extension.Name, out CodecKind? kind) && kind == CodecKind.Json)
            ? from look in LookLibrary.Import(file)
              let edit = new LookEdit.Saved(look)
              from saved in LookLibrary.Edit(Document, edit, DarkroomWords.Undo(edit, Looks, LocalText.Culture))
              select unit
            : Attached(new FileSetting(file)).ToFin(Fault.Of(UIReason.Unfit, file)).Map(Apply);

    private Option<EffectEdit> Attached(EffectReader<Option<Effect>> file)
        => LastOpen.Bind(effect => effect.Read(file)).Map(static EffectEdit (effect) => new EffectEdit.Replace(effect))
           || EffectCatalog.Standard.Kinds.Filter(static kind => kind is EffectKind<ColorMatch> or EffectKind<ColorLut>)
               .Rev().Choose(kind => kind.First.Read(file)).Head
               .Map(static EffectEdit (effect) => new EffectEdit.Insert(effect with { Id = Guid.CreateVersion7() }));

    // --- [SOURCES]

    internal static IO<Unit> Write(RhinoDoc doc, Func<DarkroomView, DarkroomView> change) => ViewOf(doc).Write(new Commit<DarkroomView>("", view => change(view)));

    internal static IO<T> PickingCamera<T>(RhinoDoc doc, IO<T> pick)
        => (Scopes.Acquired(ViewOf(doc).Write(new Commit<DarkroomView>("", view =>
                Fault.Unless(!view.PlacingCamera, RhinoReason.Taken, doc).Map(_ => view with { PlacingCamera = true }))),
            _ => Write(doc, static view => view with { PlacingCamera = false })) >> pick).Bracket();

    internal static StateSource<DarkroomView> ViewOf(RhinoDoc doc)
        => s_views.GetValue(doc, static target => Moded(target, StateSource.Held(new DarkroomView()), Ref(Option<(Guid Viewport, Guid Mode)>.None)));

    public static StateSource<DarkroomState> Of(RhinoDoc doc) {
        StateSource<DarkroomView> view = ViewOf(doc);
        StateSource<LookLibrary> looks = LookLibrary.Of(doc);
        StateSource<DarkroomState> state = StateSource.Join(
            StateSource.Join(StateSource.Join(
                DarkroomSnapshot.Of(doc), looks, RenderQueue.Of(doc), DeliveryReading.Of(doc), view,
                static (grade, library, queue, delivery, shown) => (Grade: grade, Looks: library, Queue: queue, Delivery: delivery, View: shown),
                static parts => parts),
                QueueRun.Reading.State(doc), static (parts, run) => (Parts: parts, Run: run), static held => held.Parts),
            PictureReading.Of(doc, view, looks.Read),
            (held, picture) => new DarkroomState(doc, held.Parts.Grade.Stack, held.Parts.Grade.ActiveLook, held.Parts.Looks,
                held.Parts.Queue, held.Run, held.Parts.Delivery, picture, held.Parts.View),
            static room => (Parts: (new DarkroomSnapshot(room.Stack, room.ActiveLook), room.Looks, room.Queue, room.Delivery, room.View), room.Run));
        PictureCache cache = PictureCache.Of(doc);
        return state with { Read = state.Read.Bind(rooms => rooms.MapM(room => cache.Standing(room).Bind(DeliveryReading.WithPlan))) };
    }

    private static StateSource<DarkroomView> Moded(RhinoDoc doc, StateSource<DarkroomView> view, Ref<Option<(Guid Viewport, Guid Mode)>> replaced)
        => view with {
            Write = commit =>
                from before in view.Read
                from written in view.Write(commit)
                from shown in view.Read
                let current = shown.Head.Bind(static next => next.DisplayMode)
                from moded in current == before.Head.Bind(static prior => prior.DisplayMode)
                    ? unitIO
                    : current.Match(
                        Some: mode => Viewports.Edit(doc, new ViewportSet.One(new ViewportTarget.Active()), viewport =>
                            from held in atomicIO(() => replaced.Value)
                            from original in held.Map(IO.pure).IfNone(use(Calls.Of(() => viewport.DisplayMode)).Map(display => (Viewport: viewport.Id, Mode: display.Id)).Bracket())
                            from shows in Displayed(viewport, mode)
                            from kept in replaced.Exchange(prior => prior || Some(original))
                            select unit,
                            new Redraw.AllViews()).OnMainThread.Map(static _ => unit),
                        None: () => replaced.Exchange(static _ => None).Bind(prior => prior.Traverse(kept => Restored(doc, replaced, kept)).As()).Map(static _ => unit))
                select unit,
        };

    private static IO<Unit> Restored(RhinoDoc doc, Ref<Option<(Guid Viewport, Guid Mode)>> replaced, (Guid Viewport, Guid Mode) kept)
        => Viewports.Edit(doc, new ViewportSet.One(new ViewportTarget.Id(kept.Viewport)), viewport => Displayed(viewport, kept.Mode), new Redraw.AllViews())
            .OnMainThread.Map(static _ => unit)
            | @catch(error => replaced.Exchange(held => held || Some(kept)).Bind(_ => IO.fail<Unit>(error)));

    private static IO<Unit> Displayed(RhinoViewport viewport, Guid mode) => DisplayModes.With(mode, found => IO.lift(() => ignore(viewport.DisplayMode = found)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
