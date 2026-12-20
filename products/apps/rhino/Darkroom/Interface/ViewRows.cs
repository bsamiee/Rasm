using System.Drawing;
using System.Numerics;
using System.Runtime.Intrinsics;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Hosting;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.Presentation;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rhino;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record ViewAddition {
    internal sealed record ThisCamera : ViewAddition;
    internal sealed record Placed : ViewAddition;
    internal sealed record Motion : ViewAddition;
    internal sealed record Existing(RenderView View) : ViewAddition;
    internal sealed record Animated(AnimationSequence Sequence) : ViewAddition;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ViewRows {

    // --- [VIEWS]

    private static readonly Field<DarkroomState, Option<Key>> s_chosen = new(
        Property.Of(static (DarkroomState room) => room.View.Entry)
            .Mapped(static id => id.Map(DarkroomInterface.KeyOf), static key => key.Traverse(DarkroomInterface.IdOf).As()));

    public static Command<DarkroomState> Settings { get; } =
        Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Views.Settings"), static room => DarkroomSettings.Page.Show(room.Document));

    public static Command<DarkroomState> AddView { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "AddView.Open"), static room => Added(room));

    public static Items<DarkroomState, QueuedRender> Entries { get; } = Row.Each(static (DarkroomState room) => room.Queue.Entries) with {
        Arrangement = new Arrangement.List { ExpandSelection = true },
        Selected = s_chosen,
        Identity = Some<Func<QueuedRender, Key>>(static entry => DarkroomInterface.KeyOf(entry.Id)),
        Added = AddView,
        Face = Entry,
        Activated = Some<Func<DarkroomState, QueuedRender, IO<Unit>>>(static (room, entry) => Stand(room, entry)),
        Renamed = Some(Renamed),
        Removable = false,
    };

    private static Item<QueuedRender> Proof(DarkroomState room, QueuedRender entry)
        => new(entry.Label) {
            Picture = Picture(room, entry),
            Progress = (room.Run.Missing(entry.Id) || room.Run.Skipped(entry.Id)).Map<Progress>(static reason => new Progress.Failed(Error.New(reason))),
        };

    private static Item<QueuedRender> Entry(DarkroomState room, QueuedRender entry)
        => Proof(room, entry) with {
            Actions = [
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Stand"), held => Stand(room, held)),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, entry.Active ? "Strip.Omit" : "Strip.Include"),
                    held => Changed(room, held.Id, DarkroomWords.Write(LocalText.Culture, held.Active ? "Strip.Omit" : "Strip.Include"),
                        current => current with { Active = !held.Active })),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Size"), held => Asked(room, held, SizeField(room),
                    next => DarkroomWords.Write(LocalText.Culture, "Undo.View.Size", ("view", held.Label),
                        ("size", SizeOf(next.Size, CameraRows.PlannedCamera(room, next)))))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.CustomSize"), held =>
                    (held.Size switch {
                        RenderSize.Fixed { Pixels: var pixels } => IO.pure(pixels),
                        RenderSize.Viewport => held.SourceCamera(room.Document).Map(static view => view.Pixels),
                    }).Bind(dimensions => DarkroomPanel.Asked(room.Document, new Question<Size>(DarkroomWords.Write(LocalText.Culture, "Views.CustomSize"), dimensions,
                           new Group<Size>(
                               Dimension(DarkroomWords.Write(LocalText.Culture, "Views.Width"), static size => size.Width, static (size, width) => new Size(width, size.Height)),
                               Dimension(DarkroomWords.Write(LocalText.Culture, "Views.Height"), static size => size.Height,
                                   static (size, height) => new Size(size.Width, height)))) {
                           Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
                       }, pixels => {
                            RenderSize size = new RenderSize.Fixed(pixels);
                            return Changed(room, held.Id, DarkroomWords.Write(LocalText.Culture, "Undo.View.Size",
                                ("view", held.Label), ("size", SizeOf(size))), current => current with { Size = size });
                       }))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Clay"), held => ClayFor(room, held)),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Overscan"), held => Asked(room, held, Row.Of(static (QueuedRender item) => item.Overscan),
                    static _ => DarkroomWords.Write(LocalText.Culture, "Views.Overscan"))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Series"), held => SeriesFor(room, held)),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Look"), held =>
                    Chosen(room, "Views.Look", held.Look,
                           [None, .. room.Looks.Stacks.Map(static look => Some(look.Id))],
                           id => new Item<Option<Guid>>(id.Match(
                               Some: key => room.Looks.FindStack(key).Map(static look => look.DisplayName(LocalText.Culture))
                                   .IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Views.UnavailableLook")),
                               None: static () => DarkroomWords.Write(LocalText.Culture, "Views.DocumentLook"))),
                           id => Changed(room, held.Id,
                               id.Bind(room.Looks.FindStack).Map(look => DarkroomWords.Write(LocalText.Culture, "Undo.View.Look",
                                       ("view", held.Label), ("look", look.DisplayName(LocalText.Culture))))
                                   .IfNone(DarkroomWords.Write(LocalText.Culture, "Undo.View.DocLook", ("view", held.Label))),
                               current => current with { Look = id }))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Duplicate"),
                    held => Edited(room, DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", held.Label)), queue => queue.Duplicated(held.Id))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Remove"),
                    held => Edited(room, DarkroomWords.Write(LocalText.Culture, "Undo.View.Removed", ("view", held.Label)), queue => queue.Removed(held.Id))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.RenderAgain"), held => QueueRun.Act(room.Document, new RunAct.Now(held))),
            ],
        };

    private static Field<QueuedRender, RenderSize> SizeField(DarkroomState room) {
        Seq<(RenderSize Size, string Label)> papers = FrameRatio.Regional(FrameRatio.RegionOf(LocalText.Culture))
            .Map(static paper => (Size: (RenderSize)paper.RenderSize, Label: DarkroomWords.Write(LocalText.Culture, "Views.PaperSize", ("sheet", paper.Size.Name)))).Strict();
        return new Field<QueuedRender, RenderSize>(Property.Of(static (QueuedRender held) => held.Size) with {
            Domain = entry => new Domain<RenderSize>.Offered(entry.Size.Cons(
                PixelsOf(entry.Size, CameraRows.PlannedCamera(room, entry)).Filter(static pixels => pixels.Width > 0 && pixels.Height > 0)
                    .ToSeq().Bind<RenderSize>(pixels => FrameRatio.Presets((double)pixels.Width / pixels.Height).Map<RenderSize>(static size => size))
                    + room.Queue.Sizes + papers.Map(static paper => paper.Size)).Distinct()),
        }) {
            Face = (entry, value) => new Item<RenderSize>(papers.Find(paper => paper.Size == value).Map(static paper => paper.Label)
                .IfNone(() => SizeOf(value, CameraRows.PlannedCamera(room, entry)))),
            Control = ControlForm.Menu,
        };
    }

    private static Field<Size, int> Dimension(string name, Func<Size, int> read, Func<Size, int, Size> write)
        => new(new Property<Size, int>(new Key.Named(name), name, size => Some(read(size))) {
            Write = Some<Func<Size, int, Fin<Size>>>((size, dimension) => write(size, dimension)),
            Domain = static _ => new Domain<int>.Measured(Scale.Count.Within(1d, int.MaxValue)),
        });

    private static Option<Size> PixelsOf(RenderSize size, Option<CameraView> camera)
        => size switch {
            RenderSize.Viewport => camera.Map(static view => view.Pixels),
            RenderSize.Fixed { Pixels: var pixels } => Some(pixels),
        };

    private static string SizeOf(RenderSize size, Option<CameraView> camera = default)
        => PixelsOf(size, camera).Map(pixels => DarkroomWords.Write(LocalText.Culture, "Views.PixelSize", ("w", pixels.Width), ("h",
            pixels.Height))).IfNone(DarkroomWords.Write(LocalText.Culture, "Views.Viewport"));

    private static IO<Unit> Asked<T>(DarkroomState room, QueuedRender entry, Field<QueuedRender, T> field, Func<QueuedRender, string> commit) where T : notnull
        => DarkroomPanel.Asked(room.Document,
            new Question<QueuedRender>(field.Member.Name, entry, new Group<QueuedRender>(field)) { Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")) },
            next => Changed(room, entry.Id, commit(next), current => field.Member.Read(next)
                .ToFin(Fault.Of(DarkroomReason.Missing, field.Member.Name)).Bind(value => field.Member.Written(current, value))));

    private static IO<Unit> ClayFor(DarkroomState room, QueuedRender entry)
        => DarkroomPanel.Asked(room.Document, new Question<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Clay"), entry,
               new Group<QueuedRender>([
                   new Field<QueuedRender, bool>(Property.Of(static (QueuedRender held) => held.Clay)
                       .Mapped(static clay => clay.IsSome, enabled => Conversions.Present(enabled, entry.Clay.IfNone(static () => new Clay())))),
                   .. Group.Derived<Clay>().Map(static fields => fields.Under<QueuedRender>(
                       static held => held.Clay, static (held, clay) => held with { Clay = Some(clay) }))])) {
            Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
        }, next => Changed(room, entry.Id, DarkroomWords.Write(LocalText.Culture, "Views.Clay"), current => current with { Clay = next.Clay }));

    private static IO<Unit> SeriesFor(DarkroomState room, QueuedRender entry)
        => entry.Series.Map(series => series.Moves ? CameraRows.Timed(room, entry, series)
               : DarkroomPanel.Asked(room.Document, new Question<Queue.Series>(DarkroomWords.Write(LocalText.Culture,
                   "Views.Series"), series, Group.Derived<Queue.Series>()) {
                   Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
               }, next => Changed(room, entry.Id, DarkroomWords.Write(LocalText.Culture, "Views.Series"), current => current with { Series = Some(next) })))
           .IfNone(() => CameraRows.Motion(room, Some(entry)));

    private static IO<Unit> Renamed(DarkroomState room, QueuedRender entry, Edit<string> edit)
        => when(edit.Phase == EditPhase.Commit, IO.lift(edit.From(Some(entry.Label)).Map(static name => name.Trim()))
            .Bind(name => Changed(room, entry.Id, DarkroomWords.Write(LocalText.Culture, "Undo.View.Renamed", ("after", name)),
                current => current with { Name = Conversions.Present(name) }))).As();

    private static IO<Unit> Changed(DarkroomState room, Guid id, string commit, Func<QueuedRender, Fin<QueuedRender>> change)
        => Edited(room, commit, queue => queue.Entries.Find(entry => entry.Id == id)
            .ToFin(Fault.Of(DarkroomReason.Missing, id)).Bind(change).Map(queue.Replaced));

    private static IO<Unit> Edited(DarkroomState room, string commit, Func<RenderQueue, Fin<RenderQueue>> change) => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(commit, change));

    // --- [ADDITION]

    private static IO<Unit> Added(DarkroomState room)
        => from native in AnimationSequence.Read(room.Document)
               | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<AnimationSequence>.None))
           let current = new ViewAddition.ThisCamera()
           from added in Chosen(room, "AddView.Open", current,
               [current, new ViewAddition.Placed(), new ViewAddition.Motion(), .. room.Queue.Offered
               .Map<ViewAddition>(static view => new ViewAddition.Existing(view)), .. native.Map<ViewAddition>(static sequence => new ViewAddition.Animated(sequence)).ToSeq()], Addition, view => Added(room, view))
           select added;

    private static Item<ViewAddition> Addition(ViewAddition addition)
        => addition switch {
            ViewAddition.ThisCamera => new(DarkroomWords.Write(LocalText.Culture, "Camera.SaveCurrent")),
            ViewAddition.Placed => new(DarkroomWords.Write(LocalText.Culture, "AddView.PlaceCamera")),
            ViewAddition.Motion => new(DarkroomWords.Write(LocalText.Culture, "Camera.AddMotion")),
            ViewAddition.Existing { View: var view } => new(CameraRows.Source(view)),
            ViewAddition.Animated { Sequence: var sequence } => new(DarkroomWords.Write(LocalText.Culture, sequence.Kind switch {
                AnimationKind.Sun { Window.CaptureType: Rhino.DocObjects.AnimationProperties.CaptureTypes.DaySunStudy } => "AddView.Sun",
                AnimationKind.Sun => "AddView.SeasonalSun",
                AnimationKind.Turntable or AnimationKind.Orbit => "AddView.Turntable",
                AnimationKind.CameraAndTarget => "AddView.Path",
                AnimationKind.Flythrough => "AddView.FlyThrough",
                AnimationKind.Keyframes => "Camera.Connect",
            })) {
                Note = Some(sequence.Kind is AnimationKind.Sun { Window: var window }
                    ? DarkroomWords.Write(LocalText.Culture, "AddView.SunRange", ("start", window.Start.ToString("g", LocalText.Culture)),
                        ("end", window.End.ToString("g", LocalText.Culture)))
                    : DarkroomWords.Write(LocalText.Culture, "AddView.Frames", ("count", sequence.Frames))),
            },
        };

    private static IO<Unit> Added(DarkroomState room, ViewAddition addition)
        => addition switch {
            ViewAddition.ThisCamera => SavedCamera(room, new ViewportTarget.Active(), None),
            ViewAddition.Placed => CameraRows.Start(room.Document, "AddView.PlaceCamera",
from stopped in CameraRows.Stop(room.Document)
from placed in CameraRows.Picking(room.Document,
    from location in PickedCameraPoint(room.Document, "AddView.CameraLocation")
    from camera in new CameraSource.Port(location.Source).Read(room.Document)
    from target in PickedCameraPoint(room.Document, "AddView.CameraTarget", Some(location.Point), Some(camera))
    from aimed in IO.lift(camera.Aimed(location.Point, target.Point))
    select (location.Source, Camera: aimed))
from saved in SavedCamera(room, placed.Source, Some(placed.Camera))
select unit),
            ViewAddition.Motion => CameraRows.Motion(room, None),
            ViewAddition.Existing { View: var view } =>
                from id in QueuedRender.Identify(room.Document, view)
                from entry in RenderQueue.Add(room.Document, QueuedRender.Of(view) with { SourceId = id })
                from selected in Select(room, entry)
                select unit,
            ViewAddition.Animated { Sequence: var sequence } => RenderQueue.AddedAnimation(room.Document, sequence, QueuedRender.Of(new RenderView.Active()))
                .Bind(entry => Select(room, entry)),
        };

    private static IO<(ViewportTarget Source, Point3d Point)> PickedCameraPoint(RhinoDoc doc, string prompt, Option<Point3d> start = default,
        Option<CameraView> camera = default)
        => Prompt.Of(DarkroomWords.Write(LocalText.Culture, prompt), new PointRequest {
            Base = start,
            Guide = new() { Elevator = ElevatorMode.FromPlane },
            Preview = (from opening in camera from eye in start select fun((PointMove move) =>
                opening.Aimed(eye, move.At).ToOption().Map(CameraRows.Frustum).IfNone(Widget.Empty))),
        }, pick => Viewports.With(doc, pick.View.Map(static view => view.Viewport).IfNone(static () => new ViewportTarget.Active()), row =>
            IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport) == Space.Model && pick.Point.IsValid
                   && start.ForAll(origin => origin.DistanceTo(pick.Point) > doc.ModelAbsoluteTolerance), RhinoReason.Invalid, pick.Point)
                .Map(_ => (row.Target, pick.Point))))).Ask(doc);

    internal static IO<Unit> SavedCamera(DarkroomState room, ViewportTarget source, Option<CameraView> camera, Option<Queue.Series> series = default)
        => from stopped in CameraRows.Stop(room.Document)
           from named in NamedViews.Table.Entries(room.Document).OnMainThread
           let basis = DarkroomWords.Write(LocalText.Culture, camera.IsSome ? "AddView.CameraName" : "AddView.ThisCamera")
           from name in IO.lift(StateName.Validated(NextName(named, basis)))
           let entry = QueuedRender.Of(new RenderView.Named(name)) with { Series = series }
           let label = DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label))
           let view = camera.Map<NamedState>(held => new NamedCameraState(name, held) { Template = Some(source) }).IfNone(() => new NamedViewState(name, source))
           from committed in Commits.Commit(room.Document, label,
               from namedView in NamedStates.Apply(room.Document, [view])
               from id in QueuedRender.Identify(room.Document, entry.View)
               from added in Edited(room, label, queue => queue.Added(entry with { SourceId = id }))
               select added, echo: true)
           from selected in Select(room, entry)
           select unit;

    internal static string NextName(Seq<NamedEntry> named, string basis)
        => Enumerable.InfiniteSequence(2, 1).Select(index => string.Create(LocalText.Culture, $"{basis} {index}")).Prepend(basis)
            .First(name => !named.Exists(entry => NamedViews.Table.Comparer.Equals(entry.Name, name)));

    internal static IO<Unit> Chosen<T>(DarkroomState room, string message, T initial, Seq<T> options, Func<T, Item<T>> face, Func<T, IO<Unit>> accepted)
        where T : notnull
        => DarkroomPanel.Asked(room.Document, CameraRows.Choices(message, initial, options, face), accepted);

    internal static IO<Unit> Stand(DarkroomState room, QueuedRender entry, Option<int> frame = default, bool showViewport = false)
        => CameraRows.Navigate(room.Document,
            from state in DarkroomState.ViewOf(room.Document).Read
            from queue in RenderQueue.Of(room.Document).Read
            let view = state.Head.IfNone(room.View)
            let historical = !showViewport && (room.Walking || room.Walled || room.Run.Running || room.Run.Paused)
            let queued = queue.Head.Bind(held => held.Entries.Find(found => found.Id == entry.Id))
            let run = room.Run.Entries.Find(found => found.Id == entry.Id)
            from current in IO.lift((historical ? run || queued : queued || run).ToFin(Fault.Of(DarkroomReason.Missing, entry.Id)))
            let moment = Moment(view, current, frame)
            from print in historical ? Printed(room, current.Id, moment).Bind(LocatedPrint)
                : IO.pure(Option<(KeptGeneration Kept, Option<CameraView> Camera)>.None)
            from pictured in print.Traverse(stored => IO.lift(room.Run.Grade(current, room.Looks, room.Stack))
                .Map(grade => (stored.Kept, Grade: grade))).As()
            from camera in print.Bind(static stored => stored.Camera).Match(Some: IO.pure, None: () => current.Camera(room.Document, moment))
            from stood in Land(room.Document, camera, room.Picture.LiveViewport)
            from selected in DarkroomState.Write(room.Document, held => Located(room, held, current, moment, pictured) with {
                ShowViewport = print.IsNone && (showViewport || held.ShowViewport),
            })
            select unit);

    internal static IO<Unit> Stand(RhinoDoc doc, CameraView camera)
        => CameraRows.Navigate(doc, Land(doc, camera), background: false);

    private static IO<Unit> Land(RhinoDoc doc, CameraView camera, Option<Guid> viewport = default)
        => (from shown in DarkroomPanel.Interface.Show(doc)
            from mount in shown.Session.Mounted
            from port in Viewports.With(doc, viewport.Map<ViewportTarget>(static id => new ViewportTarget.Id(id)).IfNone(static () => new ViewportTarget.Active()),
                static row => IO.pure((row.Target, Redraw: new Redraw.View(row.View))))
            let target = port.Target
            let viewports = new ViewportSet.One(target)
            let timing = DarkroomInterface.Move
            from here in new CameraSource.Port(target).Read(doc)
            from destination in IO.lift(camera.In(here.Unit).Sized(here.Pixels))
            from moved in destination.SameProjection(here) ? unitIO : mount.Theme.Motion == MotionLevel.Full
                ? new CameraMove(viewports, destination, timing.Length,
                    share => timing.Easing.At(Fraction.Clamped((float)share)).Map(static at => at.Progress).IfNone(share),
                    port.Redraw) { Clock = DarkroomPlugIn.Clock }.Drive(doc).Bind(static motion => motion.Completed)
                : destination.Write(doc, viewports, port.Redraw).Map(unit)
            select unit).Bracket().OnMainThread;

    private static IO<Unit> Select(DarkroomState room, QueuedRender entry)
        => CameraRows.Stop(room.Document) >> DarkroomState.Write(room.Document, view => Positioned(view, entry, Moment(view, entry, None)));

    private static DarkroomView Positioned(DarkroomView view, QueuedRender entry, int moment)
        => view with {
            Entry = Some(entry.Id),
            Moment = moment,
            PinnedPrints = [],
            PinnedGrade = None,
            CameraFrame = Conversions.Present(entry.Series.Exists(static series => series.Moves), (Entry: entry.Id, Frame: moment)),
        };

    private static DarkroomView Located(DarkroomState room, DarkroomView view, QueuedRender entry, int moment, Option<(KeptGeneration Kept, EffectChain Grade)> print)
        => print.Fold(Positioned(view, entry, moment), (next, stored) => next with {
            PinnedPrints = room.Run.Committed.Find(entry.Id).IfNone([]).AddOrUpdate(moment, stored.Kept),
            PinnedGrade = Some(stored.Grade),
        });

    private static int Moment(DarkroomView view, QueuedRender entry, Option<int> frame)
        => int.Clamp((frame || view.Entry.Filter(id => id == entry.Id).Map(_ => view.Moment)).IfNone(0), 0, int.Max(0, entry.Frames - 1));

    // --- [PANEL]

    private static readonly ColorValue s_ink = new ColorValue.Ink(Ink.Strong);
    private static readonly ColorValue s_failure = new ColorValue.Hue(PaletteHue.Failed);
    private static readonly StyleRole s_band = new();
    private static readonly StyleRole s_line = new();

    internal static View Stage((PhysicalAxis Axis, float Height) layout, View heading, Seq<View> sections, Seq<View> controls, Option<string> hint = default) {
        (PhysicalAxis axis, float height) = layout;
        bool wide = axis == PhysicalAxis.Horizontal;
        View title = heading with {
            BoxSizing = new BoxSizing(wide ? DarkroomInterface.Fixed(262f) : Sizing.Fill, DarkroomInterface.Fixed(wide ? 54f : height < 730f ? 47f : 52f)),
        };
        ViewStyle clear = ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Points(0f)), (StyleLength.Inset, new Metric.Points(0f))] };
        ViewStyle linked = new() { Strokes = Seq(new Stroke(s_ink)) };
        ViewStyle outlined = clear with {
            Text = s_ink,
            Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.31f)))),
            Lengths = [(StyleLength.Extent, new Metric.Points(34f)), (StyleLength.Radius, new Metric.Points(5f))],
            States = [(StyleState.Hovered, new ViewStyle { Strokes = Seq(new Stroke(s_ink)) }),
                (StyleState.Pressed, new ViewStyle { Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.145f)))) })],
        };
        View body = new View.Flex(axis, title.Cons(wide ? sections.Map(static section => section.BoxSizing.Width is Sizing.Fixed ? section
            : new View.Scroll(PhysicalAxis.Vertical, section.Stretched(PhysicalAxis.Horizontal)) {
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(294f), Sizing.Fill),
            }) : sections)) { Align = UnitPoint.Start, Style = Spacing(wide ? 18f : 5f) }.Stretched(axis.Cross);
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Scroll(axis, body).Grown(),
            Rule,
            new View.Flex(PhysicalAxis.Horizontal, controls.Map(static control => control.Stretched(PhysicalAxis.Horizontal))) {
                Style = Spacing(10f) with { Rules = Spacing(10f).Rules.Combine(new StyleSheet([(StyleRole.Button, outlined)])) },
            }.Stretched(PhysicalAxis.Horizontal),
            .. hint.Map<View>(Note).ToSeq()]) {
            Align = UnitPoint.Center,
            Style = new(s_band) {
                Rules = new([
                (s_band, clear with { Lengths = [(StyleLength.Gap, new Metric.Points(8f))] }),
                (StyleRole.ListRow, clear with {
                    Within = [(StyleRole.Well, ViewStyle.Unpainted with { Clip = Clipping.Content, Lengths = [(StyleLength.Radius, new Metric.Points(2f))] })],
                    States = [
                        (StyleState.Chosen, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Highlighted, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Hovered, clear),
                        (StyleState.Refused, clear with { Text = s_ink, Within = [(StyleRole.Caption, new ViewStyle { Text = s_failure })] }),
                    ],
                }),
                (StyleRole.Button, clear with { Text = s_ink, Lengths = [(StyleLength.Extent, new Metric.Points(25f))] }),
                (StyleRole.Toggle, outlined with { Lengths = [(StyleLength.Extent, new Metric.Points(12f)), (StyleLength.Radius, new Metric.Points(2f))],
                    States = [(StyleState.Chosen, clear with { Strokes = Seq(new Stroke(s_ink)), Text = s_ink })], }),
                (StyleRole.Checkmark, new ViewStyle { Lengths = [(StyleLength.Icon, new Metric.Points(12f))] }),
            ]),
            },
        }.Grown();
    }

    internal static View Heading(string title, string summary, params Seq<View> end)
        => new View.Flex(PhysicalAxis.Horizontal, [
            new View.Flex(PhysicalAxis.Vertical, new View.Text(title) {
                Role = TypeRole.Title, MaxLines = 1, Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }, Note(summary)) { Style = Spacing(0f) }.Stretched(PhysicalAxis.Horizontal),
            .. end,
        ]) { Align = UnitPoint.Leading };

    internal static View Line(string caption, View value, TypeRole? role = null, float height = 25f) {
        Key label = new Key.Named(caption).Caption();
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(caption) { Key = label, Role = role ?? TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
            value.LabelledBy(label)) {
            Align = UnitPoint.Leading,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(Some<Metric>(new Metric.Points(height)), None) }),
        };
    }

    internal static View Section(string caption, Seq<View> rows, Option<View> reading = default)
        => new View.Flex(PhysicalAxis.Vertical, [
            Rule, Line(caption, reading.IfNone(static () => new View.Layers()), TypeRole.Heading, 30f), .. rows,
        ]) { Style = Spacing(0f) }.Stretched(PhysicalAxis.Horizontal);

    private static View Rule { get; } = DarkroomInterface.Rule(PhysicalAxis.Horizontal);

    internal static Look Spacing(float gap) => new(s_line) { Rules = new([(s_line, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(gap))] })]) };

    internal static View.Layers Button(string name, Option<IO<Unit>> run, Option<string> help = default)
        => new(new View.Text(name) { Role = TypeRole.Body, MaxLines = 1 }) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Button) { States = run.IsSome ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with { Part = run.Map<Part>(work => new Part.Press(_ => work)), Help = help.Map<View>(Note) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name },
        };

    internal static View Setting<T>(string name, T current, Seq<T> choices, Func<T, string> label, Func<T, IO<Unit>> update) where T : notnull {
        Seq<T> options = choices.Add(current).Distinct().Strict();
        Bound<T> selected = new(new Key.Named(name), name, Some(current), edit =>
            edit.Phase == EditPhase.Commit ? IO.lift(edit.Change(current)).Bind(update) : unitIO) { Settable = true };
        return Line(name, options.Count is 1 ? new View.Text(label(current)) : new Rasm.Presentation.Controls.Choice<T>(new Chosen<T>.One(selected)) {
            Form = ControlForm.Menu,
            Offered = Some(options),
            Face = value => new Item<T>(label(value)),
        });
    }

    // --- [VIEWS]

    internal static View Body(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form)
        => room.Run.Running || room.Run.Paused || room.Run.Work.Exists(static work => work.Status is WorkStatus.Ready) || room.MorningWall
            ? SessionPage(room, layout, form) : Planned(room, layout, form);

    internal static Arrangement.List Thumbnails(float width, float height)
        => new() { Thumbnail = Some(new BoxSizing(DarkroomInterface.Fixed(width), DarkroomInterface.Fixed(height))), Separators = true };

    private static View Planned(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        RunReading run = room.Run;
        HashMap<Guid, Seq<RenderFinding>> issues = run.Refusals;
        Seq<QueuedRender> entries = room.Queue.Entries;
        Seq<QueuedRender> chosen = entries.Filter(entry => entry.Active && !issues.ContainsKey(entry.Id)).Strict();
        Instant now = DarkroomPlugIn.Now;
        bool follows = room.Queue.Target is QueueTarget.Here or QueueTarget.OtherRhino { Quits: false } && run.OtherDocument.IsSome;
        Instant scheduled = now + QueueRun.Delay(room.Queue.Starts, now).IfNone(NodaTime.Duration.Zero);
        Option<Instant> start = follows ? run.OtherDocument.Bind(static other => other.Finish).Map(finish => Instant.Max(scheduled, finish))
            : Conversions.Present(!chosen.IsEmpty, scheduled);
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans = chosen.Map(entry => (Entry: entry, Time: run.Time(entry), Share: 1f)).Strict();
        Option<NodaTime.Duration> expected = spans.IsEmpty ? None : spans.Traverse(static span => span.Time).As()
            .Map(static times => times.Fold(NodaTime.Duration.Zero, static (total, time) => total + time));
        Option<Instant> end = from at in start from duration in expected select at + duration;
        int count = chosen.Count;
        Option<string> estimate = Conversions.Present(count is 0, DarkroomWords.Write(LocalText.Culture, "Views.AllOff"))
            || expected.Map(Span);
        Option<QueuedRender> At(Key key) => entries.Find(entry => key.Within(DarkroomInterface.KeyOf(entry.Id)));
        Option<QueuedRender> indicated = form.State.Hovered.Bind(At) || room.Chosen || entries.Head;
        Option<Guid> linked = indicated.Map(static entry => entry.Id);
        View time = Timeline(room, form.State, spans, linked, estimate, start, end);
        bool wide = layout.Axis == PhysicalAxis.Horizontal;
        View summary = new View.Adaptive(context => {
            float minimum = 10f * context.Theme.Host.ControlHeight;
            bool sideBySide = !wide && context.Width >= minimum;
            float available = float.Max(context.Theme.Control, layout.Height - minimum);
            float mapWidth = float.Min(sideBySide ? context.Width / 2f : context.Width, available * (float)KeyPlanSnapshot.Aspect);
            View camera = new Plan(room) {
                Hover = form.State.Hovered,
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(mapWidth), Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) },
            };
            return new View.Flex(sideBySide ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical,
                camera, time.Stretched(PhysicalAxis.Horizontal)) { Gap = Gap.Inner, Align = UnitPoint.Center };
        });
        IO<Unit> chooseStyle = ViewportComparison.Read(room.Document).Bind(comparison =>
            Chosen(room, "Views.ViewportStyle", comparison.Current, comparison.Current.Cons(comparison.Styles),
                static choice => new Item<ViewportStyleChoice>(choice.Name), choice => comparison.Apply(room, choice)));
        string styleLabel = DarkroomWords.Write(LocalText.Culture, "Views.ViewportStyle");
        string comparisonLabel = DarkroomWords.Write(LocalText.Culture, "Views.CompareStyles");
        View.Layers compareStyles = Button(comparisonLabel, Some(ViewportComparison.Open(room)), Some(comparisonLabel));
        View overview = new View.Flex(PhysicalAxis.Vertical, [Rule,
            summary,
            new View.Flex(PhysicalAxis.Horizontal, [
                Line(styleLabel, Button(room.Picture.LiveStyle.Map(static mode => mode.Name).IfNone(styleLabel), Some(chooseStyle), Some(styleLabel)))
                    .Stretched(PhysicalAxis.Horizontal),
                compareStyles with { Views = DarkroomPanes.IconFor("Compare").Map<View>(static icon => new View.Glyph(icon)).ToSeq() },
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
            .. Conversions.Present(room.View.ShowViewport && room.Picture.Frame.IsSome,
                Button(DarkroomWords.Write(LocalText.Culture, "Views.ShowPicture"), Some(DarkroomState.Write(room.Document,
                    static view => view with { ShowViewport = false }))).Stretched(PhysicalAxis.Horizontal)).ToSeq(),
            Rule]) {
            Gap = Gap.Inner,
            BoxSizing = new BoxSizing(wide ? DarkroomInterface.Fixed(205f) : Sizing.Fill, Sizing.Content),
        };
        Field<QueuedRender, RenderSize> sizes = SizeField(room);
        CollectionView<QueuedRender> views = new(Entries.Member.In(form.State), entry => {
            Seq<RenderFinding> blocked = issues.Find(entry.Id).IfNone([]);
            Seq<Remedy> remedies = toSeq(blocked.Where(static issue => issue.Remedy.IsSome).DistinctBy(static issue => issue.Asset))
                .Choose(static finding => finding.Remedy).Strict();
            Item<QueuedRender> face = Entry(room, entry);
            string name = DarkroomPanes.CameraName(room, Some(entry));
            return face with {
                Name = name,
                On = blocked.IsEmpty ? Some(Row.Of(static (QueuedRender held) => held.Active) with { Control = ControlForm.Check, Name = name }) : None,
                Value = blocked.IsEmpty ? Some<Field<QueuedRender>>(sizes) : None,
                Omitted = !entry.Active || !blocked.IsEmpty,
                Reading = (blocked.IsEmpty, entry.Active) switch {
                    (true, true) => run.Time(entry).Map(Span),
                    (true, false) => Some(DarkroomWords.Write(LocalText.Culture, "Views.Off")),
                    (false, _) => Some(DarkroomWords.Write(LocalText.Culture, "Views.LeftOut")),
                },
                Note = blocked.IsEmpty ? entry.Series.Map(series => DarkroomWords.Write(LocalText.Culture, "AddView.Frames", ("count", series.Count)))
                    : blocked.Count > 1 && blocked.ForAll(static issue => issue.Asset.IsSome)
                        ? Some(DarkroomWords.Write(LocalText.Culture, "Check.MissingFiles", ("count", blocked.Count)))
                    : blocked.Head.Map(issue => Finding(room, issue).Name),
                Progress = blocked.Head.Map<Progress>(static finding => new Progress.Failed(finding.Reason)),
                Actions = remedies.Head.Map(first => (Command<QueuedRender>)Row.Run<QueuedRender>(remedies.Count is 1 ? first.Caption
                    : DarkroomWords.Write(LocalText.Culture, "Check.FindThem"), _ => remedies.MapM(static step => step.Run).Map(static _ => unit)) with {
                    Emphasis = Emphasis.Primary,
                }).ToSeq() + face.Actions,
            };
        }, static entry => DarkroomInterface.KeyOf(entry.Id)) {
            Find = form.Filter, Pictures = form.Pictures, Removable = false,
            Arrangement = Thumbnails(62f, 40f) with { ScrollChosenIntoView = true },
            Hover = form.State.Hovered,
            Chosen = Some(new Bound<Selection>(Entries.Member.Key, Entries.Member.Name, Some<Selection>(new Selection.One(room.View.Entry.Map(DarkroomInterface.KeyOf))),
                edit => edit.Phase == EditPhase.Commit
                    ? IO.lift(edit.Change(new Selection.One(room.View.Entry.Map(DarkroomInterface.KeyOf))))
                        .Bind(selection => selection.Lead.Bind(key => entries.Find(entry => key == DarkroomInterface.KeyOf(entry.Id)))
                            .Map(entry => Stand(room, entry)).IfNone(unitIO))
                    : unitIO) { Settable = true }),
            Activated = Some<Func<QueuedRender, IO<Unit>>>(entry => Stand(room, entry)),
            Renamed = Some<Func<QueuedRender, Edit<string>, IO<Unit>>>((entry, edit) => Renamed(room, entry, edit)),
        };
        View.Layers compare = Button(DarkroomWords.Write(LocalText.Culture, "Views.Compare"), Some(DarkroomState.Write(room.Document, view =>
            view.Wall is WallState.Every ? (room with { View = view }).ShutWall().View : view with { Wall = new WallState.Every(view.Wall.Seen) })));
        View title = Heading(DarkroomWords.Write(LocalText.Culture, "Views.CountTitle"), DarkroomWords.Write(LocalText.Culture,
            "Views.Count", ("tonight", count), ("total", entries.Count)),
            compare with { Views = DarkroomPanes.IconFor("Wall").Map<View>(static icon => new View.Glyph(icon)).ToSeq() },
            Button(DarkroomWords.Write(LocalText.Culture, "AddView.Open"), Some(Added(room))) with {
                Views = DarkroomPanes.IconFor("Add").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
            });
        Option<string> hint = run.Summary(DarkroomPlugIn.Zone)
            || run.SpaceShortage.Map(shortage => DarkroomWords.Write(LocalText.Culture, "Night.NoRoom", ("frames", shortage.MissingFrames),
                ("missing", DarkroomWords.FormatBytes(shortage.MissingBytes, LocalText.Culture))))
            || Conversions.Present(count is 0, DarkroomWords.Write(LocalText.Culture, "Night.NoViewOn"))
            || start.Filter(_ => follows).Map(at => end.Match(
                Some: ready => DarkroomWords.Write(LocalText.Culture, "Night.AfterReady", ("start", Clock(at)), ("ready", Clock(ready))),
                None: () => DarkroomWords.Write(LocalText.Culture, "Night.AfterStart", ("start", Clock(at)))))
            || run.OtherDocument.Filter(_ => follows).Map(other => DarkroomWords.Write(LocalText.Culture, "Run.WaitingFor", ("doc", other.DocumentName)));
        string verb = room.Queue.Target is QueueTarget.JobFile ? DarkroomWords.Write(LocalText.Culture, "Night.SaveJob")
            : count is 0 ? DarkroomWords.Write(LocalText.Culture, "Night.RenderViews")
            : run.OtherDocument.Filter(_ => follows).Map(other => DarkroomWords.Write(LocalText.Culture, "Night.RenderAfter", ("doc", Path.GetFileNameWithoutExtension(other.DocumentName))))
                .IfNone(() => DarkroomWords.Write(LocalText.Culture, entries.Exists(entry => entry.Active
                    && issues.ContainsKey(entry.Id)) ? "Night.RenderOther" : "Night.RenderCount", ("count", count)));
        Option<IO<Unit>> render = Conversions.Present(count > 0 && !run.Findings.Found.Exists(static finding => finding.Grade is CheckGrade.Refusal && finding.Job.IsNone),
            QueueRun.Act(room.Document, new RunAct.Start(room.Queue.Target)));
        return Stage(layout, title, [
            .. run.OtherDocument.Map(other => Other(other, form)).ToSeq(),
            overview, views,
            .. room.Chosen.Map(entry => CameraRows.Section(room, entry)).ToSeq(),
            .. run.Findings.Found.IsEmpty && room.View.Region.IsNone ? Seq<View>() : Seq<View>(form with { Groups = [Checks, Region] }),
            Schedule(room),
        ], [Button(verb, render), .. Conversions.Present(run.CanResume,
                Button(DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Some(QueueRun.Act(room.Document, new RunAct.Resume())))).ToSeq(),
            .. Conversions.Present(run.Work.Exists(static work => work.Checkpoint.IsSome || work.Status is WorkStatus.Completed),
                Button(DarkroomWords.Write(LocalText.Culture, "Morning.Review"), Some(Review(room.Document)))).ToSeq()], hint);
    }

    private static CollectionView<OtherRunSummary> Other(OtherRunSummary other, Form<DarkroomState> form) {
        Key key = DarkroomInterface.KeyOf(other.ActiveView.Id);
        Option<ItemPicture> picture = other.DocumentSerial.Map<ItemPicture>(serial => new ItemPicture.Live((serial, other.ActiveView, other.Completed), size =>
            from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial)).OnMainThread
            from states in DarkroomState.Of(doc).Read
            from state in IO.lift(states.Head.ToFin(Fault.Of(DarkroomReason.Missing, serial)))
            from image in RunPicture(state, other.ActiveView, state.Run.TakeOf(other.ActiveView.Id),
                state.Run.Grade(other.ActiveView, state.Looks, state.Stack)).Render(size)
            select image));
        Option<IO<Unit>> show = other.DocumentSerial.Map(QueueRun.ActivateOther);
        return new(new Bound<Seq<OtherRunSummary>>(key, other.DocumentName, Some(Seq(other)), static _ => unitIO),
            held => new Item<OtherRunSummary>(held.DocumentName) {
                Picture = picture,
                Reading = held.Finish.Map(Clock),
                Note = Some(DarkroomWords.Write(LocalText.Culture, "Night.OtherFrame", ("view", held.ActiveView.Label), ("done", held.Completed), ("total", held.Total))),
                Progress = Some<Progress>(new Progress.Running(Some((Done: held.Completed, held.Total)))),
                Actions = show.Map(run => (Command<OtherRunSummary>)Row.Run<OtherRunSummary>(DarkroomWords.Write(LocalText.Culture, "Night.ShowIt"), _ => run)
                    with { Emphasis = Emphasis.Primary }).ToSeq(),
            }, _ => key) {
            Arrangement = Thumbnails(62f, 40f),
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = show.Map<Func<OtherRunSummary, IO<Unit>>>(run => _ => run),
        };
    }

    private static Group<DarkroomState> Region { get; } = new(
        Row.Change(DarkroomWords.Write(LocalText.Culture, "Views.AddRegion"), static (DarkroomState room) =>
            room with { Queue = room.Queue.Added(room.Now with { Id = Guid.CreateVersion7() }) }),
        Row.Change(DarkroomWords.Write(LocalText.Culture, "Views.ClearRegion"), static (DarkroomState room) => room with { View = room.View with { Region = None } })) {
        Shown = static room => room.View.Region.IsSome,
    };

    public static Seq<Group<DarkroomState>> Groups => [new(Entries), Checks, Region];

    // --- [SCHEDULE]

    private static View Schedule(DarkroomState room) {
        QueueSettings settings = room.Run.Settings;
        bool locked = room.Run.Running || room.Run.Paused || room.Run.Work.Exists(static work => work.Status is WorkStatus.Ready);
        NoticeSettings notice = settings.Notices;
        string start = DarkroomWords.Write(LocalText.Culture, "Night.Start");
        LocalTime shown = room.Queue.Starts.IfNone(() => DarkroomPlugIn.Now.InZone(DarkroomPlugIn.Zone).TimeOfDay);
        Bound<LocalTime> clock = new(new Key.Named(nameof(RenderQueue.Starts)), start, Some(shown),
            edit => edit.Phase == EditPhase.Commit ? IO.lift(edit.Change(shown)).Bind(at => SetStart(Some(at))) : unitIO) {
            Settable = true,
        };
        IO<Unit> SetStart(Option<LocalTime> at) => Edited(room, start, queue => queue with { Starts = at });
        View Preference<T>(string key, T value, Seq<T> choices, Func<T, string> label, Func<QueueSettings, T, QueueSettings> change) where T : notnull
            => locked ? Line(DarkroomWords.Write(LocalText.Culture, key), new View.Text(label(value)))
                : Setting(DarkroomWords.Write(LocalText.Culture, key), value, choices, label, next =>
                    from prior in DarkroomSettings.Stored.Read
                    from saved in DarkroomSettings.Stored.Write(prior with { Queue = change(prior.Queue, next) })
                    from refreshed in QueueRun.RefreshPreflight(room.Document)
                    select unit);

        string place = DarkroomWords.Write(LocalText.Culture, "Night.RunIn");
        View target = locked ? Line(place, new View.Text(PlaceText(room.Run.Work.Bind(static work => work.Data.Target).IfNone(room.Queue.Target))))
            : Setting(place, room.Queue.Target, QueueTarget.All(room.Queue.Output), PlaceText,
                next => Edited(room, place, queue => queue with { Target = next }));
        View failure = Preference("Night.OnFailure", room.Run.Work.Filter(_ => locked).Bind(static work => work.Data.Failure).IfNone(settings.Failure),
            [new TakeFailure.Skip(), new TakeFailure.Last(), new TakeFailure.Stop()],
            static failure => DarkroomWords.Write(LocalText.Culture, failure switch {
                TakeFailure.Skip => "Night.Failure.Skip",
                TakeFailure.Last => "Night.Failure.Last",
                TakeFailure.Stop => "Night.Failure.Stop",
            }),
            static (held, value) => held with { Failure = value });
        View after = Preference("Night.Afterwards", settings.After,
            [None, Some<MachinePower>(new MachinePower.Sleep()), Some<MachinePower>(new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))],
            static choice => DarkroomWords.Write(LocalText.Culture, choice.Map(static power => power switch {
                MachinePower.Sleep => "Night.After.Sleep",
                MachinePower.ShutDown => "Night.After.ShutDown",
            }).IfNone("Night.After.StayOn")),
            static (held, value) => held with { After = value });
        View notify = Preference("Night.Notify", notice,
            [notice with { Here = true, Phone = false }, notice with { Here = false, Phone = false },
                .. Conversions.Present(notice.Topic.IsSome, notice with { Here = true, Phone = true }).ToSeq()],
            static settings => DarkroomWords.Write(LocalText.Culture,
                settings.Phone && settings.Topic.IsSome ? "Night.Tells.Phone" : settings.Here ? "Night.Tells.Rhino" : "Night.Tells.Nobody"),
            static (held, value) => held with { Notices = value });
        return Section(DarkroomWords.Write(LocalText.Culture, locked ? "Night.Session" : "Night.Schedule"), [
            .. locked ? Seq<View>() : Seq(Line(start, new View.Opening(
                new View.Flex(PhysicalAxis.Horizontal, new View.Text(DarkroomWords.StartText(room.Queue.Starts, LocalText.Culture)),
                    new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) { Align = UnitPoint.Center },
                new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical,
                    Button(DarkroomWords.Write(LocalText.Culture, "Night.Start.Now"), Some(SetStart(None))),
                    Button(DarkroomWords.Write(LocalText.Culture, "Night.Midnight"), Some(SetStart(Some(LocalTime.Midnight)))),
                    new DateField<LocalTime>(clock)))))),
            target, failure, after, notify,
        ]) with {
            Behavior = Behavior.None with {
                Menu = [
                    Row.Run<Unit>(DarkroomWords.Write(LocalText.Culture, "Views.Settings"), _ => DarkroomSettings.Page.Show(room.Document)),
                    Row.Run<Unit>(DarkroomWords.Write(LocalText.Culture, "Night.Priority"), _ => Priority(room)),
                    .. Conversions.Present(!locked, (Command<Unit>)Row.Run<Unit>(DarkroomWords.Write(LocalText.Culture, "Night.RefreshChecks"),
                        _ => QueueRun.RefreshPreflight(room.Document))).ToSeq(),
                ],
            },
        };
    }

    private static IO<Unit> Priority(DarkroomState room)
        => DarkroomPanel.Asked(room.Document, new Question<RenderQueue>(DarkroomWords.Write(LocalText.Culture, "Night.Priority"), room.Queue,
               new Group<RenderQueue>(Row.Of(static (RenderQueue queue) => queue.Priority))),
           next => Edited(room, DarkroomWords.Write(LocalText.Culture, "Night.Priority"), queue => queue with { Priority = next.Priority }));

    private static Group<DarkroomState> Checks { get; } = new(
        new Items<DarkroomState, RenderFinding>(new Property<DarkroomState, Seq<RenderFinding>>(new Key.Named(nameof(Checks)),
            DarkroomWords.Write(LocalText.Culture, "Check.BeforeTonight"),
            static room => Some(room.Run.MissingAssets + room.Run.Findings.Found.Filter(static finding => finding.Asset.IsNone)))) {
            Ordered = false,
            Removable = false,
            Arrangement = new Arrangement.List(),
            Face = Finding,
        }) { Name = DarkroomWords.Write(LocalText.Culture, "Check.BeforeTonight"), Shown = static room => !room.Run.Findings.Found.IsEmpty };

    private static Item<RenderFinding> Finding(DarkroomState room, RenderFinding finding) {
        Seq<Guid> affected = finding.Asset.Bind(room.Run.Affected.Find).IfNone([]);
        Seq<string> names = room.Queue.Entries.Filter(entry => affected.Exists(id => id == entry.Id))
            .Map(entry => DarkroomPanes.CameraName(room, Some(entry)));
        bool block = (finding.Reason.AsIterable() + finding.Reason.Inner.ToSeq().AsIterable())
            .Exists(static error => !error.FoldM(static leaf => guard<Seq>(leaf is Fault<RhinoReason> fault
                && (fault.Reason == Some(RhinoReason.Unreadable) || fault.Reason == Some(RhinoReason.Mismatched)))).As().IsEmpty);
        string title = finding.Asset.Map(path =>
            DarkroomWords.Write(LocalText.Culture, block ? "Check.MovedBlock" : "Check.MissingTexture", ("file", Path.GetFileName(path)))).IfNone(finding.Reason.Message);
        return new Item<RenderFinding>(title) {
            Note = names.IsEmpty ? finding.Owner.Filter(owner => !string.Equals(owner, title, StringComparison.Ordinal))
                : Some(DarkroomWords.Write(LocalText.Culture, "Check.InViews", ("owner", finding.Owner
                    .IfNone(finding.Reason.Message)), ("views", DarkroomWords.FormatList(names, LocalText.Culture)))),
            Actions = finding.Remedy.Map(remedy => (Command<RenderFinding>)Row.Run<RenderFinding>(
                finding.Asset.IsSome ? DarkroomWords.Write(LocalText.Culture, block ? "Check.Locate" : "Check.FindIt") : remedy.Caption, _ => remedy.Run)).ToSeq()
                + Conversions.Present(!finding.Objects.IsEmpty, (Command<RenderFinding>)Row.Run<RenderFinding>(DarkroomWords.Write(LocalText.Culture, "Check.SelectObjects"),
                    held => IO.lift(() => ignore(room.Document.Objects.Select(held.Objects))).OnMainThread)).ToSeq(),
        };
    }

    private static string PlaceText(QueueTarget target)
        => DarkroomWords.Write(LocalText.Culture, target switch {
            QueueTarget.Here => "Night.Place.Here",
            QueueTarget.OtherRhino { Quits: true } => "Night.Place.OtherQuit",
            QueueTarget.OtherRhino => "Night.Place.Other",
            QueueTarget.JobFile => "Night.Place.JobFile",
        });

    // --- [NIGHT]

    public static Items<DarkroomState, QueuedRender> NightEntries { get; } = Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named(nameof(NightEntries)), DarkroomWords.Write(LocalText.Culture, "Night.Title"),
            static room => Some(room.Run.Entries)),
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("Rendering"), DarkroomWords.Write(LocalText.Culture, "Night.Title"),
            static room => Some(room.Run.Rendering.Map(DarkroomInterface.KeyOf)))),
        Weight = Some<Func<DarkroomState, QueuedRender, float>>(static (room, entry) =>
            room.Run.Skipped(entry.Id).IsSome ? 0f : (float)room.Run.Time(entry).Map(static span => span.TotalSeconds).IfNone(entry.Frames)),
        Face = static (room, entry) => SessionRow(room, entry),
        Activated = Some<Func<DarkroomState, QueuedRender, IO<Unit>>>(Select),
        Added = None,
        Ordered = false,
        Renamed = None,
    };

    internal static View.Flex Bar(DarkroomState room, QueuedRender entry, Sizing width, Fraction share, Option<Guid> chosen) {
        bool selected = chosen == Some(entry.Id);
        bool failed = (room.Run.Running || room.Run.Paused || room.MorningWall) && room.Run.Skipped(entry.Id).IsSome;
        ColorValue color = failed ? s_failure : DarkroomInterface.Inked(selected ? Fraction.MaxValue : Fraction.Create(0.55f));
        string name = DarkroomPanes.CameraName(room, Some(entry));
        string time = room.Run.Time(entry).Map(Span).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Views.NoTime"));
        return new(PhysicalAxis.Horizontal, new View.Layers {
            Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Fills = Seq<Material>(new Material.Solid(color)) })]) },
            BoxSizing = new BoxSizing(new Sizing.Share(share), Sizing.Fill),
        }) {
            Key = DarkroomInterface.KeyOf(entry.Id), Align = UnitPoint.Leading,
            BoxSizing = new BoxSizing(width, Sizing.Fill),
            Behavior = Behavior.None with {
                Part = new Part.Press(_ => room.Run.Running || room.Run.Paused ? Select(room, entry) : Stand(room, entry)),
                Help = Note($"{name} · {time}"),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name, Help = time },
            Style = new(StyleRole.Well) {
                Rules = new([(StyleRole.Well, new ViewStyle {
                Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.12f)))),
                Strokes = selected ? Seq(new Stroke(s_ink)) : Seq<Stroke>(),
            })]),
            },
        };
    }

    private static View Timeline(DarkroomState room, Snapshot<DarkroomState> state,
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans, Option<Guid> chosen, Option<string> estimate, Option<Instant> start, Option<Instant> end) {
        bool timed = spans.ForAll(static span => span.Time.IsSome);
        Seq<View> bars = spans.Map<View>(span => {
            float weight = timed ? span.Time.Map(static time => (float)time.TotalSeconds).IfNone(0f) : span.Entry.Frames;
            return Bar(room, span.Entry, new Sizing.Grow(Factor.Clamped(weight)), Fraction.Clamped(span.Share),
                state.Hovered.Exists(key => key.Within(DarkroomInterface.KeyOf(span.Entry.Id))) ? Some(span.Entry.Id) : chosen);
        });
        string caption = DarkroomWords.Write(LocalText.Culture, room.Run.Running || room.Run.Paused ? "Run.Queue" : "Views.RenderTime");
        Option<string> ready = end.Map(Clock) || Conversions.Present(estimate.IsNone && !spans.IsEmpty,
            DarkroomWords.Write(LocalText.Culture, "Night.NoEstimate"));
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
                .. estimate.Map<View>(Note).ToSeq(),
            ]) { Align = UnitPoint.Leading },
            new View.Flex(PhysicalAxis.Horizontal, bars) {
                Style = Spacing(2f), BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(0.25f))),
            },
            .. start.IsNone && ready.IsNone ? [] : Seq<View>(new View.Flex(PhysicalAxis.Horizontal,
                start.Map<View>(at => Note(Clock(at))).IfNone(static () => new View.Layers()).Stretched(PhysicalAxis.Horizontal),
                ready.Map<View>(Note).IfNone(static () => new View.Layers())) {
                Align = UnitPoint.Leading,
            }),
        ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
    }

    private static View SessionPage(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        RunReading run = room.Run;
        bool morning = room.MorningWall;
        bool scheduled = !morning && run.Work.Exists(static work => work.Status is WorkStatus.Ready);
        Instant now = DarkroomPlugIn.Now;
        Option<Instant> start = run.Work.Bind(static work => work.Checkpoint).Map(static checkpoint => checkpoint.Started)
            || run.Work.Filter(work => scheduled && work.VisibleAt > now).Map(static work => work.VisibleAt);
        Option<(NodaTime.Duration Remaining, Instant Finish)> forecast = run.Estimate.Filter(_ => run.CanControlRenderer && !run.Paused && !run.Delivering)
            .Bind(static estimate => estimate.Prediction);
        Option<Instant> end = morning ? run.Work.Map(static work => work.UpdatedAt) : forecast.Map(static time => time.Finish);
        Seq<QueuedRender> entries = morning ? room.Proofs : run.Entries;
        HashSet<Guid> available = morning ? toHashSet(room.MorningPrints.Map(static entry => entry.Id)) : [];
        HashSet<Guid> selected = available.Except(room.View.LeftOut);
        int saved = entries.Count(entry => morning ? available.Contains(entry.Id)
            : run.TakeOf(entry.Id).Exists(take => take.Frames.Count == entry.Frames && take.SkippedAt.IsNone));
        string title = DarkroomWords.Write(LocalText.Culture, morning ? "Morning.Title" : run.Paused ? "Run.Paused" : scheduled ? "Run.Queued" : "Night.Title");
        string summary = DarkroomWords.Write(LocalText.Culture, morning ? "Morning.Ready" : run.Delivering ? "Run.Publishing" : "Run.Saved",
            ("done", saved), ("total", entries.Count));
        Option<NodaTime.Duration> elapsed = from first in start from last in end where last >= first select last - first;
        Option<string> estimate = morning ? elapsed.Map(Span) : forecast.Map(time => DarkroomWords.Write(LocalText.Culture, "Run.Left", ("span", Span(time.Remaining))));
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans = entries.Map(entry =>
            (Entry: entry, Time: run.Time(entry), Share: (float)SavedFrames(run, entry) / int.Max(1, entry.Frames))).Strict();
        Seq<QueuedRender> pending = spans.Filter(span => span.Share < 1f && run.Skipped(span.Entry.Id).IsNone).Map(static span => span.Entry).Strict();
        TakeFailure onFailure = run.Work.Bind(static work => work.Data.Failure).IfNone(run.Settings.Failure);
        Seq<QueuedRender> ordered = toSeq(pending.OrderBy(entry => run.Rendering == Some(entry.Id) ? 0
            : onFailure is TakeFailure.Last && run.TakeOf(entry.Id).Exists(static take => take.PriorFailure.IsSome) ? 2 : 1)).Strict();
        HashMap<Guid, (Option<Instant> Start, Option<Instant> Finish)> due = toHashMap(ordered
            .Scan((Entry: Guid.Empty, Start: Option<Instant>.None, Finish: Conversions.Present(forecast.IsSome, now)),
                (previous, next) => (next.Id, previous.Finish, from at in previous.Finish from remaining in run.Left(next.Id) select at + remaining))
            .Skip(1).Map(static date => (date.Entry, (date.Start, date.Finish))));
        HashMap<Guid, long> sizes = room.Delivery.Plan.Map(plan => toHashMap(plan.Files.OfType<PlannedFile.Print>().GroupBy(static file => file.View)
            .Select(static group => (group.Key, long.CreateSaturating(toSeq(group).Map(static file => (Int128)file.WrittenBytes.IfNone(file.EstimatedBytes)).Sum()))))).IfNone([]);
        Seq<long> quoted = toSeq(selected).Choose(sizes.Find).Filter(static count => count > 0).Strict();
        long bytes = long.CreateSaturating(quoted.Map(static count => (Int128)count).Sum());
        Option<string> figure = morning ? Some(selected.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Morning.None")
            : quoted.Count == selected.Count ? DarkroomWords.FormatBytes(bytes, LocalText.Culture)
            : DarkroomWords.Write(LocalText.Culture, "Morning.Selected", ("count", selected.Count)))
            : run.Estimate.Filter(static estimate => estimate.Total > 0).Map(static estimate => (double)estimate.Completed / estimate.Total)
                .Map(share => share.ToString("P0", LocalText.Culture));
        Bound<Seq<QueuedRender>> rows = (morning ? WallEntries : NightEntries).Member.In(form.State);
        CollectionView<QueuedRender> list = new(rows, entry => SessionRow(room, entry, sizes.Find(entry.Id), due.Find(entry.Id)),
            static entry => DarkroomInterface.KeyOf(entry.Id)) {
            Arrangement = Thumbnails(70f, 48f),
            Chosen = Some(new Bound<Selection>(NightEntries.Member.Key, NightEntries.Member.Name,
                Some<Selection>(new Selection.One((morning ? room.View.Entry : run.Rendering).Map(DarkroomInterface.KeyOf))), static _ => unitIO)),
            Hover = form.State.Hovered,
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = Some<Func<QueuedRender, IO<Unit>>>(entry => morning ? OpenPrint(room, entry) : Select(room, entry)),
        };
        bool clear = !selected.IsEmpty && selected.Count == available.Count;
        View prints = morning ? Section(DarkroomWords.Write(LocalText.Culture, "Files.Prints"), [list],
            Some<View>(Button(DarkroomWords.Write(LocalText.Culture, clear ? "Morning.Clear" : "Morning.All"),
                Conversions.Present(!available.IsEmpty, DarkroomState.Write(room.Document, view => view with {
                    LeftOut = clear ? view.LeftOut.Union(available) : view.LeftOut.Except(available),
                }))))) : list;
        View heading = Heading(title, summary, figure.Map<View>(value => new View.Text(value) { Role = morning ? TypeRole.Title : TypeRole.Figure }).ToSeq());
        Seq<View> controls = morning ? [
            Button(selected.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Files.Choose")
                : DarkroomWords.Write(LocalText.Culture, "Morning.Deliver", ("count", selected.Count)),
                Conversions.Present(!selected.IsEmpty, Page(room, DarkroomInterface.Files, view => view with { DeliveryRun = run.Work.Map(static work => work.Id) }))),
            Button(DarkroomWords.Write(LocalText.Culture, "Morning.Close"), Some(Page(room, DarkroomInterface.Views))),
        ] : [
            .. Conversions.Present(run.CanControlRenderer && !run.Delivering, Button(DarkroomWords.Write(LocalText.Culture, run.Paused ? "Run.Resume" : "Run.Pause"),
                Some(QueueRun.Act(room.Document, run.Paused ? new RunAct.Continue() : new RunAct.Pause())))).ToSeq(),
            Button(DarkroomWords.Write(LocalText.Culture, "Run.Stop"), Some(QueueRun.Act(room.Document, new RunAct.Stop()))),
        ];
        Option<string> hint = morning ? Conversions.Present(selected.IsEmpty, DarkroomWords.Write(LocalText.Culture,
            available.IsEmpty ? "Morning.NoSaved" : "Morning.Choose")) : scheduled ? run.Summary(DarkroomPlugIn.Zone)
            : Conversions.Present(!run.Delivering, DarkroomWords.Write(LocalText.Culture,
                !run.CanControlRenderer ? "Run.PauseThere" : run.Paused ? "Run.Held" : run.CanPause ? "Run.PauseHonest" : "Run.PauseRestart"));
        return Stage(layout, heading, [
            new View.Flex(PhysicalAxis.Vertical, Rule, Timeline(room, form.State, spans, run.Rendering, estimate, start, end)) {
                BoxSizing = new BoxSizing(layout.Axis == PhysicalAxis.Horizontal ? DarkroomInterface.Fixed(210f) : Sizing.Fill, Sizing.Content),
            },
            prints, .. morning ? Seq<View>() : Seq(Schedule(room)),
        ], controls, hint);
    }

    private static Item<QueuedRender> SessionRow(DarkroomState room, QueuedRender entry, Option<long> bytes = default,
        Option<(Option<Instant> Start, Option<Instant> Finish)> due = default) {
        RunReading run = room.Run;
        Option<TakeProgress> take = run.TakeOf(entry.Id);
        bool morning = room.MorningWall;
        bool available = morning && IsPrint(room, entry);
        int frames = take.Map(static progress => progress.Frames.Count).IfNone(0);
        bool active = run.Rendering == Some(entry.Id);
        bool retrying = run.Retrying.Exists(ids => ids.Contains(entry.Id));
        bool deferred = run.Running && !active && frames < entry.Frames && run.Skipped(entry.Id).IsNone
            && run.Work.Bind(static work => work.Data.Failure).IfNone(run.Settings.Failure) is TakeFailure.Last
            && take.Exists(static progress => progress.PriorFailure.IsSome);
        Fin<EffectChain> grade = run.Grade(entry, room.Looks, room.Stack);
        Option<string> failure = run.Skipped(entry.Id)
            || Conversions.Present(morning && !available && frames is not 0, DarkroomWords.Write(LocalText.Culture, "Morning.Missing"))
            || (morning && available ? grade.Match<Option<string>>(Succ: static _ => None,
                Fail: static error => Some(error.Message)) : None);
        Option<string> savedAt = take.Bind(static progress => progress.FinishedAt).Map(at => DarkroomWords.Write(LocalText.Culture,
            take.Exists(static held => held.PriorFailure.IsSome) ? "Morning.SecondTry" : "Run.RowSaved", ("clock", Clock(at))));
        string PrintDetails() {
            string size = SizeOf(entry.Size, room.Picture.Prints.Find(entry.Id).Map(static kept => kept.Camera));
            return savedAt.Map(time => DarkroomWords.Write(LocalText.Culture, "Morning.PrintDetails", ("size", size), ("clock", time))).IfNone(size);
        }

        string retry = morning ? DarkroomWords.Write(LocalText.Culture, "Morning.Retry") : DarkroomWords.Write(LocalText.Culture, "Run.RetryLast");
        return new Item<QueuedRender>(entry.Label) {
            Picture = RunPicture(room, entry, take, grade),
            Omitted = morning && (!available || room.View.LeftOut.Contains(entry.Id)),
            On = Conversions.Present(morning && available, Row.Of(static (QueuedRender held) => held.Active) with {
                Control = ControlForm.Check,
                Name = entry.Label,
            }),
            Reading = available ? bytes.Filter(static amount => amount > 0).Map(amount => DarkroomWords.FormatBytes(amount, LocalText.Culture))
                : failure.Map(static _ => DarkroomWords.Write(LocalText.Culture, "Views.LeftOut"))
                    || (!morning ? savedAt || due.Bind(static time => time.Finish)
                        .Map(at => DarkroomWords.Write(LocalText.Culture, "Run.RowAbout", ("clock", Clock(at)))) : None),
            Note = Conversions.Present(retrying || deferred, DarkroomWords.Write(LocalText.Culture, "Run.RetryQueued"))
                || failure.Map(reason => take.Bind(static held => held.SkippedAt)
                        .Map(at => DarkroomWords.Write(LocalText.Culture, "Run.Reason", ("reason", reason), ("clock", Clock(at)))).IfNone(reason))
                || Conversions.Present(available && frames < entry.Frames, DarkroomWords.Write(LocalText.Culture, "Run.Saved", ("done", frames), ("total", entry.Frames)))
                || (morning ? Some(available ? PrintDetails() : DarkroomWords.Write(LocalText.Culture, "Morning.Unfinished"))
                          : (active, entry.Frames) switch {
                              (true, > 1) => Some(DarkroomWords.Write(LocalText.Culture, "Run.RowFrame",
                                  ("current", run.Position.Map(static frame => (long)frame.To() + 1).IfNone(frames + 1L)), ("total", entry.Frames))),
                              (true, _) => run.CurrentRender.Map(held => DarkroomWords.Write(LocalText.Culture, "Run.Elapsed", ("span", Span(held.Elapsed)))),
                              _ => due.Bind(static time => time.Start).Map(at => DarkroomWords.Write(LocalText.Culture, "Run.RowStarts", ("clock", Clock(at))))
                                  || run.Time(entry).Filter(_ => frames == entry.Frames).Map(Span),
                          }),
            Progress = failure.Map<Progress>(static reason => new Progress.Failed(Error.New(reason))) || run.Of(entry.Id),
            Actions = [
                .. Conversions.Present(morning && available, (Command<QueuedRender>)Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Morning.Open"),
                    held => OpenPrint(room, held))).ToSeq(),
                .. Conversions.Present(!retrying && run.CanRetry(entry.Id), (Command<QueuedRender>)Row.Run<QueuedRender>(retry,
                    held => QueueRun.Act(room.Document, new RunAct.Retry(held.Id))) with { Emphasis = Emphasis.Primary }).ToSeq(),
            ],
        };
    }

    private static int SavedFrames(RunReading run, QueuedRender entry) => run.TakeOf(entry.Id).Map(static take => take.Frames.Count).IfNone(0);

    internal static IO<Unit> Review(RhinoDoc doc)
        => from panel in DarkroomPanel.Interface.Show(doc, expand: true)
           from opened in panel.Session.Show(state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Views } })
           from wall in DarkroomState.Write(doc, static view => view with { Wall = new WallState.Morning(view.Wall.Seen) })
           select unit;

    // --- [WALL]

    public static Items<DarkroomState, QueuedRender> WallEntries { get; } = Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named("Prints"), DarkroomWords.Write(LocalText.Culture, "Morning.Title"), static room => Some(
            room.MorningWall ? room.Proofs.Map(entry => IsPrint(room, entry) ? entry with { Active = !room.View.LeftOut.Contains(entry.Id) } : entry) : room.Queue.Entries)) {
            Write = Some<Func<DarkroomState, Seq<QueuedRender>, Fin<DarkroomState>>>(static (room, prints) => room.MorningWall
                ? room with { View = room.View.Kept(toHashSet(room.MorningPrints.Map(static entry => entry.Id)), prints) } : room),
        },
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("PrintTarget"),
            DarkroomWords.Write(LocalText.Culture, "Morning.Title"),
            static room => Some(room.View.Wall is WallState.Every { Target: var target } ? target.Map(DarkroomInterface.KeyOf) : None)) {
            Write = Some<Func<DarkroomState, Option<Key>, Fin<DarkroomState>>>(static (room, key) => key.Traverse(DarkroomInterface.IdOf).As().Map(id => room.MorningWall
                ? id.Filter(key => room.MorningPrints.Exists(print => print.Id == key)).Fold(room, static (held,
                    entry) => held with { View = held.View with { LeftOut = held.View.LeftOut.SymmetricExcept([entry]) } })
                : room.View.Wall is WallState.Every every ? room with { View = room.View with { Wall = every with { Target = every.Target == id ? None : id } } } : room)),
        }),
        Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new Metric.Points(320f)), FillOdd = false, Spacing = Some<Metric>(new Metric.Points(20f)) },
        Face = WallRow,
        Added = None,
        Activated = Some<Func<DarkroomState, QueuedRender, IO<Unit>>>(static (room, entry) => room.MorningWall
            ? OpenPrint(room, entry) : Stand(room, entry) >> Page(room, DarkroomInterface.Picture)),
        Renamed = None,
        Ordered = false,
    };

    public static Group<DarkroomState> Wall { get; } = new() {
        Content = static (snapshot, session, theme, _) => snapshot.Targets.Head.Map(room => {
            int count = WallEntries.Member.Read(room).Map(static entries => entries.Count).IfNone(0);
            float height = session.Stage.Regions.Head.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
            float available = float.Max(theme.Control, height - (room.MorningWall ? 88f : 148f));
            return Seq<Row<DarkroomState>>(
                new Display<DarkroomState>((held, _) => Some<View>(WallHeader(held))),
                WallEntries with {
                    Arrangement = new Arrangement.Gallery {
                        FillOdd = false,
                        Tile = new Sizing.Fixed(new Metric.Controls(5f)),
                        Spacing = Some<Metric>(new Metric.Points(count > 20 ? 8f : 20f)),
                        Fit = Conversions.Present(count <= 24, (Height: (Metric)new Metric.Points(available),
                            Aspect: Factor.Clamped(1080f / 735f), Caption: (Metric)new Metric.Points(30f))),
                    },
                });
        }).IfNone([]),
    };

    private static View WallHeader(DarkroomState room) {
        string title = DarkroomWords.Write(LocalText.Culture, room.MorningWall ? "Morning.Title" : "Views.Compare");
        string selected = DarkroomWords.Write(LocalText.Culture, "Morning.Selected", ("count", room.MorningPrints.Count(entry => !room.View.LeftOut.Contains(entry.Id))));
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(title) { Role = TypeRole.Title },
            (room.MorningWall ? (View)Note(selected) : new View.Layers()).Stretched(PhysicalAxis.Horizontal),
            Button(DarkroomWords.Write(LocalText.Culture, "Morning.Close"), Some(DarkroomState.Write(room.Document, view => (room with { View = view }).ShutWall().View)))) {
            Align = UnitPoint.Center,
        }.Stretched(PhysicalAxis.Horizontal);
    }

    private static Item<QueuedRender> WallRow(DarkroomState room, QueuedRender entry)
        => room.MorningWall ? SessionRow(room, entry) : Proof(room, entry) with {
            Note = Conversions.Present(room.View.Wall is WallState.Every { Target: var target } && target == Some(entry.Id), DarkroomWords.Write(LocalText.Culture, "Wall.PickLook"))
                || entry.Look.Map(id => room.Looks.FindStack(id).Map(look => DarkroomWords.Write(LocalText.Culture, "Wall.Wears",
                        ("look", look.DisplayName(LocalText.Culture))))
                    .IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Views.UnavailableLook"))),
        };

    private static bool IsPrint(DarkroomState room, QueuedRender entry)
        => room.Run.HasKept(entry.Id);

    private static Option<int> SelectedMoment(DarkroomState room, QueuedRender entry)
        => room.View.Entry.Filter(id => id == entry.Id).Map(_ => room.View.Moment);

    private static ItemPicture.Live RunPicture(DarkroomState room, QueuedRender entry, Option<TakeProgress> take, Fin<EffectChain> grade) {
        Option<KeptGeneration> print = SelectedMoment(room, entry).Bind(at => room.Run.Generation(entry.Id, at)) || room.Run.AvailablePrints.Find(entry.Id);
        bool live = room.Run.Rendering == Some(entry.Id) && room.Picture.Frame.IsSome && room.Picture.Active.Exists(render => render.Id == room.Picture.SourceId);
        DarkroomState proof = room with { View = room.View with { Entry = Some(entry.Id), Moment = print.Map(static kept => kept.Moment.To()).IfNone(0), Preview = None } };
        PictureCache cache = PictureCache.Of(room.Document);
        return new((entry, take, print, grade, room.Run.Work.Map(static work => work.Id), LiveRevision: live ? room.Picture.Revision : 0L), size =>
            live ? RenderPicture.Frame(cache, room, grade, None, size)
                : IO.lift(grade).Bind(stack => RenderPicture.Entry(cache, proof, entry, Some(stack), size, allowKept: print.IsSome, print: print)));
    }

    private static IO<Unit> OpenPrint(DarkroomState room, QueuedRender entry)
        => CameraRows.Navigate(room.Document,
            from kept in OpenedPrint(room, entry)
            from stored in IO.lift(kept.ToFin(Fault.Of(DarkroomReason.Missing, entry.Label)))
            from grade in IO.lift(room.Run.Grade(entry, room.Looks, room.Stack))
            from stood in stored.Camera.Traverse(held => Land(room.Document, held, room.Picture.LiveViewport)).As()
            from shown in Page(room, DarkroomInterface.Views, view => Located(room, view, entry, stored.Kept.Moment.To(), Some((stored.Kept, grade))) with {
                ShowViewport = false,
                Plain = false,
                Preview = None,
            })
            select unit);

    private static IO<Option<(KeptGeneration Kept, Option<CameraView> Camera)>> OpenedPrint(DarkroomState room, QueuedRender entry)
        => SelectedMoment(room, entry).Traverse(moment => Printed(room, entry.Id, moment).Bind(LocatedPrint)).As()
            .Bind(selected => selected.Flatten().Match(Some: value => IO.pure(Some(value)), None: () =>
                LocatedPrint(room.Run.AvailablePrints.Find(entry.Id))));

    private static IO<Option<KeptGeneration>> Printed(DarkroomState room, Guid entry, int moment)
        => room.Run.Work.IsNone ? KeptFrames.At(entry, moment) : IO.pure(room.Run.Generation(entry, moment));

    private static IO<Option<(KeptGeneration Kept, Option<CameraView> Camera)>> LocatedPrint(Option<KeptGeneration> generation)
        => generation.Traverse(kept => KeptFrames.Metadata(kept, KeptSize.Picture, static metadata =>
            KeptFrames.Field<CameraView>(metadata, nameof(CameraView))).Map(camera => camera.Map(found => (Kept: kept, Camera: found))))
            .As().Map(static found => found.Flatten());

    internal static ItemPicture.Live Picture(DarkroomState room, QueuedRender entry)
        => new((room.Stack, room.Looks, room.View.Preview, entry, room.Run.TakeOf(entry.Id),
            Moment: room.View.Entry == Some(entry.Id) ? room.View.Moment : 0,
            Revision: room.Picture.SourceId == entry.Id ? room.Picture.Revision : 0L, Kept: KeptFrames.Revision(entry.Id)),
            size => RenderPicture.Entry(PictureCache.Of(room.Document), room, entry,
                room.View.Preview.Filter(static preview => preview is not PicturePreview.Layer).Map(preview => preview.Applied(room.Stack)), size));

    internal static IO<Unit> Page(DarkroomState room, Key page, Func<DarkroomView, DarkroomView>? change = null)
        => from shown in DarkroomPanel.Interface.Show(room.Document, expand: true)
           from closed in DarkroomState.Write(room.Document, view => {
               DarkroomView closed = (room with { View = view }).ShutWall().View;
               return change is null ? closed : change(closed);
           })
           from opened in shown.Session.Show(state => state with { Layout = state.Layout with { Tool = page } })
           select unit;

    // --- [KEY_PLAN]

    private static Key.Path CameraCoverage(Key station) => new([station, new Key.Named(nameof(CameraCoverage))]);

    internal sealed record Plan(DarkroomState Room) : View.Component {
        internal Option<Key> Hover { get; init; }
        internal static Sizing Width { get; } = new Sizing.Fixed(new Metric.Controls(2.5f));

        private static readonly PlotPlane s_plane = new PlotPlane.Cartesian(
            new Axis.Linear(AxisRange.Validated(0f, KeyPlanSnapshot.Points.Width).ThrowIfFail()),
            new Axis.Linear(AxisRange.Validated(KeyPlanSnapshot.Points.Height, 0f).ThrowIfFail()));
        private static readonly StyleRole s_coverage = new();
        private static readonly StyleRole s_station = new();
        private static readonly StyleRole s_cue = new();
        private static readonly StyleRole s_track = new();
        private static readonly Key s_liveStation = new Key.Named(nameof(KeyPlanCamera));
        private static readonly Marker s_ring = Ring();
        private static readonly Marker s_diamond = Diamond();
        private static readonly Seq<PathEffect> s_aimDash = [PathEffect.Dash.Validated([3f, 3f]).ThrowIfFail()];
        private const float StationReach = 8f;
        private static readonly ColorValue s_gray = new ColorValue.Relative(new ColorValue.Ink(Ink.Strong), ColourSpace.Oklab) {
            Scale = Vector256.Create(1d, 0d, 0d, 1d),
        };

        private static ColorValue Gray(float alpha) => s_gray with { Alpha = Fraction.Clamped(alpha) };

        public override View Drawn(Context context) {
            object key = KeyPlanSnapshot.KeyOf(Room);
            return new LivePicture(new ItemPicture.Live((key, context.Theme.Dark),
                size => KeyPlanSnapshot.Read(Room, key).Bind(snapshot => IO.lift(() => Painted(size, snapshot, context.Theme))))) {
                Presentation = Some<Func<Content<ImageSource>, View>>(content => content.Drawn(image =>
                    KeyPlanSnapshot.Held(Room.Document, key).Map(snapshot => Drawn(image, snapshot, context.Theme.Timing.Tone)).IfNone(() => Backing(image)))),
                BoxSizing = BoxSizing == BoxSizing.Content
                    ? new BoxSizing(Width, Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) }
                    : BoxSizing,
            };
        }

        private bool Chosen(KeyPlanCamera camera)
            => camera.Entry.IsNone || Room.View.Entry == camera.Entry;

        private View Drawn(ImageSource image, KeyPlanSnapshot snapshot, TimingCurve timing) {
            HashMap<Guid, QueuedRender> entries = toHashMap(Room.Queue.Entries.Map(static entry => (entry.Id, entry)));
            bool interactive = Behavior.Part.IsNone;
            Seq<KeyPlanCamera> all = snapshot.Displayed(Room.View);
            Seq<KeyPlanCamera> cameras = interactive ? all : (all.Find(Chosen) || all.Head).ToSeq();
            Seq<Pinned> coverage = Grouped(cameras.Filter(static camera => camera.Footprint.Count >= 2),
                static camera => (camera.Position, camera.Footprint),
                (camera, group) => Inked(camera, new Figure.Path(camera.Footprint) { Closed = camera.Footprint.Count >= 3 },
                    CameraCoverage(KeyOf(camera)), s_coverage, Covered(camera, timing), BehaviorFor(camera, group, station: false)));
            ViewStyle station = Station(timing);
            Seq<Pinned> stations = Grouped(cameras, static camera => Vector2.Round(camera.Position / 2f),
                (camera, group) => Inked(camera, new Figure.Points([camera.Position]) { Marker = Some(s_ring) },
                    KeyOf(camera), s_station, station, BehaviorFor(camera, group, station: true)));
            Seq<Pinned> motion = interactive ? snapshot.Tracks.Map(path => Linework(path.Plan, path.Aim ? 0.42f : 0.76f,
                path.Aim ? s_aimDash : [])) : [];
            Seq<Pinned> cues = interactive && !snapshot.Cues.IsEmpty ? Room.Chosen.Map(entry => {
                Func<Guid, int, string> labels = CameraRows.CueLabels(Room, entry);
                return snapshot.Cues.Map(cue => Cue(entry, cue, timing, labels(cue.View, cue.Frame)));
            }).IfNone([]) : [];
            Seq<Pinned> legend = interactive ? Legend(snapshot) : [];
            return new Layers(Backing(image), new Plotted(s_plane, coverage + motion + cues + stations + legend) {
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            }).Grown();

            Seq<Pinned> Grouped<T>(Seq<KeyPlanCamera> cameras, Func<KeyPlanCamera, T> key, Func<KeyPlanCamera, Seq<KeyPlanCamera>, Pinned> draw)
                => toSeq(from grouped in cameras.GroupBy(key)
                         let peers = toSeq(grouped).Strict()
                         let front = (peers.Find(Pointed) || peers.Find(Chosen)).IfNone(() => peers[0])
                         orderby Pointed(front) ? 2 : Chosen(front) ? 1 : 0
                         select draw(front, peers)).Strict();

            (Behavior Behavior, Accessible Spoken) BehaviorFor(KeyPlanCamera camera, Seq<KeyPlanCamera> group, bool station) {
                Option<QueuedRender> entry = camera.Entry.Bind(entries.Find);
                Seq<KeyPlanCamera> nearby = station ? cameras.Filter(other => Vector2.DistanceSquared(other.Position, camera.Position)
                    <= StationReach * StationReach) : group;
                return interactive ? Inspection(camera, entry, nearby.Choose(other => other.Entry.Bind(entries.Find)
                    .Map(queued => (Entry: queued, Camera: other))), snapshot.Units, station)
                    : (Behavior.None, Accessible.Derived);
            }
        }

        private Pinned Cue(QueuedRender entry, KeyPlanCue cue, TimingCurve timing, string caption) {
            bool active = Room.View.CameraFrame.Exists(frame => frame.Entry == entry.Id && frame.Frame == cue.Frame);
            Key key = CameraRows.CueKey(entry, cue);
            return new(s_plane.Center, new Mark(new Figure.Points([cue.Position]) { Marker = Some(s_diamond) }) {
                Key = Some(key),
                Inspect = false,
                Style = new Look(s_cue) {
                    States = toHashSet(Seq(Conversions.Present(active, StyleState.Chosen),
                        Hover.Filter(held => held.Within(key)).Map(static _ => StyleState.Hovered)).Somes()),
                    Rules = new([(s_cue, Station(timing) with { Fills = Seq<Material>(new Material.Solid(Gray(0.58f))) })]),
                },
                Behavior = Behavior.None with {
                    Part = Some<Part>(new Part.Press(_ => CameraRows.Seek(Room.Document, entry, cue.Frame))),
                    Help = new Adaptive(_ => Note(caption)),
                },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = caption },
            });
        }

        private static View Backing(ImageSource image)
            => new Image(image) { Rules = new ImageRules { Fit = ImageFit.Contain } }.Grown();

        private bool Pointed(KeyPlanCamera camera)
            => Hover.Exists(held => held.Within(KeyOf(camera)));

        private static Key KeyOf(KeyPlanCamera camera) => camera.Entry.Map(DarkroomInterface.KeyOf).IfNone(s_liveStation);

        private Pinned Inked(KeyPlanCamera camera, Figure figure, Key key, StyleRole role, ViewStyle style, (Behavior Behavior, Accessible Spoken) details)
            => new(s_plane.Center, new Mark(figure) {
                Key = Conversions.Present(Behavior.Part.IsNone, key),
                Inspect = false,
                Style = new(role) {
                    States = toHashSet(Seq(
                        Conversions.Present(Chosen(camera), StyleState.Chosen),
                        Conversions.Present(Pointed(camera), StyleState.Hovered)).Somes()),
                    Rules = new([(role, style)]),
                },
                Behavior = details.Behavior,
                Spoken = details.Spoken,
            });

        private static ViewStyle Covered(KeyPlanCamera camera, TimingCurve timing) {
            ViewStyle Emphasis(float fill, float edge, float width)
                => new() {
                    Fills = camera.Footprint.Count < 3 ? [] : Seq<Material>(new Material.Gradient(new ColorRamp.Smooth([
                        new Stop(Gray(fill), Fraction.MinValue),
                        new Stop(Gray(fill * 0.42f), Fraction.Half),
                        new Stop(Gray(0f), Fraction.MaxValue),
                    ]), camera.Fade)),
                    Strokes = Seq(new Stroke(Gray(edge))),
                    Lengths = [(StyleLength.Stroke, new Metric.Stems(width))],
                };
            ViewStyle pointed = Emphasis(0.31f, 0.92f, 1.1f);
            return Emphasis(0.075f, 0.22f, 0.5f) with {
                States = [(StyleState.Chosen, Emphasis(0.2f, 0.68f, 0.85f)),
                    (StyleState.Hovered, pointed), (StyleState.Focused, pointed)],
                Transition = timing,
            };
        }

        private static ViewStyle Station(TimingCurve timing) {
            static ViewStyle Ink(float alpha) => new() { Strokes = Seq(new Stroke(Gray(alpha))) };
            ViewStyle pointed = Ink(1f);
            return Ink(0.68f) with {
                Fills = Seq<Material>(),
                Lengths = [(StyleLength.Reach, new Metric.Points(StationReach))],
                States = [(StyleState.Chosen, Ink(0.87f)),
                    (StyleState.Hovered, pointed), (StyleState.Focused, pointed)],
                Transition = timing,
            };
        }

        private static Marker Ring() {
            IconSet set = IconSet.Lucide;
            float radius = set.Grid / 2f;
            using SKPathBuilder path = new();
            path.AddCircle(radius, radius, radius, SKPathDirection.Clockwise);
            path.AddCircle(radius, radius, radius - 2f * set.Stem, SKPathDirection.CounterClockwise);
            using SKPath outline = path.Detach();
            return Marked(set, outline, 3.5f);
        }

        private static Marker Diamond() {
            IconSet set = IconSet.Lucide;
            float center = set.Grid / 2f;
            using SKPathBuilder path = new();
            path.AddPoly([new(center, 0f), new(set.Grid, center), new(center, set.Grid), new(0f, center)], close: true);
            using SKPath outline = path.Detach();
            return Marked(set, outline, 5f);
        }

        private static Marker Marked(IconSet set, SKPath outline, float size)
            => new(new Rasm.Presentation.Media.Icon.Outlined(new Shape.Icon(set, Shape.Outlined.Validated(outline.ToSvgPathData()).ThrowIfFail())), size);

        private static Pinned Linework(Seq<Vector2> points, float alpha, Seq<PathEffect> patterns = default)
            => new(s_plane.Center, new Mark(new Figure.Path(points)) {
                Inspect = false,
                Style = new Look(s_track) {
                    Rules = new([(s_track, ViewStyle.Unpainted with {
                        Strokes = Seq(new Stroke(Gray(alpha)) { Patterns = patterns.IsEmpty ? [] : [patterns] }),
                        Lengths = [(StyleLength.Stroke, new Metric.Stems(0.8f))],
                    })]),
                },
            });

        private static Seq<Pinned> Legend(KeyPlanSnapshot snapshot) {
            const float Inset = 10f;
            const float Tick = 3f;
            float baseline = KeyPlanSnapshot.Points.Height - Inset;
            Seq<Pinned> compass = snapshot.NorthUp
                ? [new(new Vector2(Inset, Inset / 2f), Note(DarkroomWords.Write(LocalText.Culture, "Views.North"))) { Align = UnitPoint.Top },
                    Linework([new(Inset - Tick, Inset * 2.5f), new(Inset, Inset * 2f), new(Inset + Tick, Inset * 2.5f)], 0.65f),
                    Linework([new(Inset, Inset * 2f), new(Inset, Inset * 3f)], 0.65f)]
                : [];
            return compass + (from width in snapshot.ModelWidth
                              where !LengthUnit.IsNone(snapshot.Units.Length)
                              from domain in AxisRange.Validated(0f, (float)width).ToOption()
                              from length in new Axis.Linear(domain).Ticks(0.18f).Find(static item => item.Major && item.Value > 0f)
                              let end = Inset + (float)(length.Value / width * KeyPlanSnapshot.Points.Width)
                              select Seq<Pinned>(
                                  Linework([new(Inset, baseline - Tick), new(Inset, baseline), new(end, baseline), new(end, baseline - Tick)], 0.65f),
                                  new(new Vector2(Inset, baseline - Tick * 2f), Note(snapshot.Units.Format(length.Value))) { Align = UnitPoint.BottomLeading }))
                .IfNone([]);
        }

        private (Behavior, Accessible) Inspection(KeyPlanCamera camera, Option<QueuedRender> entry,
            Seq<(QueuedRender Entry, KeyPlanCamera Camera)> group, DocumentUnits units, bool station) {
            string caption = DarkroomPanes.CameraName(Room, entry);
            IO<Unit> Visit(QueuedRender queued) => Stand(Room, queued,
                Room.View.CameraFrame.Filter(frame => frame.Entry == queued.Id).Map(static frame => frame.Frame), showViewport: true);
            Seq<(QueuedRender Entry, string Caption)> choices = group.Count < 2 ? [] : group.Map(choice => (choice.Entry, Caption(choice.Entry))).Strict();
            HashSet<string> repeated = toHashSet(choices.GroupBy(static choice => choice.Caption, StringComparer.Ordinal)
                .Where(static same => same.Skip(1).Any()).Select(static same => same.Key));
            Seq<(QueuedRender Entry, string Name)> names = choices.Map((choice, index) => (choice.Entry, Name: repeated.Contains(choice.Caption)
                ? string.Create(LocalText.Culture, $"{choice.Caption} ({index + 1})") : choice.Caption)).Strict();
            Seq<Command<Unit>> options = names.Map(choice => (Command<Unit>)Row.Run<Unit>(choice.Name, _ => Visit(choice.Entry)) with {
                Key = DarkroomInterface.KeyOf(choice.Entry.Id),
            }).Strict();
            string label = !choices.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Views.OverlappingCameras",
                ("count", choices.Count)) : caption;
            IO<Unit> Open(QueuedRender queued) => !choices.IsEmpty
                ? ViewRows.Chosen(Room, "Views.ChooseCamera", queued, group.Map(static choice => choice.Entry),
                    candidate => new Item<QueuedRender>(names.Find(choice => choice.Entry.Id == candidate.Id).Map(static found => found.Name)
                        .IfNone(() => Caption(candidate))) {
                        Note = group.Find(choice => choice.Entry.Id == candidate.Id).Map(choice => string.Join(" · ",
                            Details(choice.Camera, units, new QuantityFormat(LocalText.Culture)))),
                    }, Visit)
                : Visit(queued);
            return (Behavior.None with {
                Part = entry.Map<Part>(queued => new Part.Press(_ => Open(queued))),
                Menu = options,
                Help = new Adaptive(context => new Flex(PhysicalAxis.Vertical, [
                    new Text(label) { Role = TypeRole.Label }, .. Details(camera, units, context.Format).Map<View>(Note),
                    .. options.Choose(static option => option.Name).Map<View>(Note),
                ]) { Gap = Gap.Inner }),
            }, station ? Accessible.Derived with { Role = entry.IsSome ? AccessRole.Button : AccessRole.Image, Label = label } : Accessible.Derived);

            string Caption(QueuedRender queued) => string.Join(" · ", Seq(DarkroomWords.Write(LocalText.Culture, "Views.CameraEntry",
                ("view", DarkroomPanes.CameraName(Room, Some(queued))), ("size", SizeOf(queued.Size, CameraRows.PlannedCamera(Room, queued)))))
                + queued.LookName(Room.Looks, Room.ActiveLook, Room.Stack).ToSeq());
        }

        private static Seq<string> Details(KeyPlanCamera located, DocumentUnits units, QuantityFormat format) {
            CameraView camera = located.Camera;
            double distance = camera.Pose.Frame.Origin.DistanceTo(camera.Pose.Target);
            string lens = located.HorizontalAngle.Map(angle => {
                (string figure, Option<string> unit) = format.Parts(new Notation.Angle { Places = Some(1) }, angle);
                return DarkroomWords.Write(format.Culture, "Views.CameraAngle", ("angle", unit.Fold(figure, static (text, symbol) => text + symbol)));
            }).IfNone(() => DarkroomWords.Write(format.Culture, "Views.CameraWidth", ("width", units.Format(camera.HorizontalWidth))));
            return [CameraRows.Projection(camera), lens,
                .. camera.EquivalentFocalLength.Map(focal => DarkroomWords.Write(format.Culture, "Views.CameraFocal",
                    ("lens", format.Write(new Notation.Physical(UnitsNet.UnitKey.ForUnit(UnitsNet.Units.LengthUnit.Millimeter)) { Places = Some(1) }, focal.Meters.ToDouble())))).ToSeq(),
                DarkroomWords.Write(format.Culture, "Views.CameraTarget", ("distance", units.Format(distance)))];
        }

        private static Fin<ImageSource> Painted(SKSizeI size, KeyPlanSnapshot snapshot, SolvedTheme theme) {
            Unicolour tone = theme.Over(Tier.Panel, None).Inked(Ink.Soft);
            (double light, _, _) = tone.GetRepresentation(ColourSpace.Oklab);
            Rgb line = new Unicolour(ColourSpace.Oklab, light, 0d, 0d).Rgb;
            SKImageInfo info = new(size.Width, size.Height, SKColorType.Rgba8888, SKAlphaType.Premul);
            using SKSurface? surface = SKSurface.Create(info);
            return Optional(surface).ToFin(Fault.Of(PresentationReason.Refused, info)).Bind(canvas => {
                canvas.Canvas.Clear(SKColors.Transparent);
                return snapshot.Lines.Traverse(coverage => {
                    SKImageInfo mask = new(KeyPlanSnapshot.Pixels.Width, KeyPlanSnapshot.Pixels.Height, SKColorType.Alpha8, SKAlphaType.Premul);
                    using SKImage? lines = SKImage.FromPixelCopy(mask, coverage.Span);
                    return Optional(lines).ToFin(Fault.Of(PresentationReason.Refused, mask)).Map(image => {
                        using SKPaint paint = new() { IsAntialias = true, ColorF = new SKColorF((float)line.R, (float)line.G, (float)line.B, 0.55f) };
                        canvas.Canvas.DrawImage(image, SKRect.Create(size.Width, size.Height), new SKSamplingOptions(SKFilterMode.Linear), paint);
                        return unit;
                    });
                }).As().Bind(_ => Optional(canvas.Snapshot()).ToFin(Fault.Of(PresentationReason.Refused, info))).Map<ImageSource>(static image => new ImageSource.Still(image));
            });
        }
    }

    // --- [WORDS]

    private static View.Text Note(string text) => new(text) { Role = TypeRole.Note };

    private static string Clock(Instant instant) => DarkroomWords.FormatClock(instant, DarkroomPlugIn.Zone, LocalText.Culture);

    private static string Span(NodaTime.Duration duration) => DarkroomWords.FormatSpan(duration, LocalText.Culture);
}
