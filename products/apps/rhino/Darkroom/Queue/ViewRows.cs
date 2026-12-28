using System.Drawing;
using System.Linq.Expressions;
using Darkroom.Cameras;
using Darkroom.Pictures;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewRows {
    private sealed record Formats(Seq<FrameRatio> Ratios, Option<UnitRect> Subject);


    // --- [ENTRIES]

    private static readonly Field<Workspace, Option<Key>> s_chosen = new(
        Property.Of(static (Workspace workspace) => workspace.View.Entry)
            .Mapped(static id => id.Map(PanelInterface.KeyOf), static key => key.Traverse(PanelInterface.IdOf).As()));

    public static Command<Workspace> Settings { get; } =
        Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Views.Settings"), static workspace => PlugInSettings.Page.Show(workspace.Document));

    public static Command<Workspace> AddView { get; } = Row.Run<Workspace>(Wording.Write(LocalText.Culture, "AddView.Open"), static workspace => Added(workspace));

    internal static Items<Workspace, QueuedRender> Entries { get; } = Row.Each(static (Workspace workspace) => workspace.Queue.Entries)
        .Styled(arrangement: new Arrangement.List { ExpandSelection = true }) with {
        Selected = s_chosen,
        Identity = Some<Func<QueuedRender, Key>>(static entry => PanelInterface.KeyOf(entry.Id)),
        Added = AddView,
        Face = Entry,
        Activated = Some<Func<Workspace, QueuedRender, IO<Unit>>>(static (workspace, entry) => Stand(workspace, entry)),
        Renamed = Some(Renamed),
        Removable = false,
    };

    internal static Item<QueuedRender> Proof(Workspace workspace, QueuedRender entry)
        => new Item<QueuedRender>(entry.Label) {
            Progress = (workspace.Run.Missing(entry.Id) || workspace.Run.Skipped(entry.Id)).Map<Progress>(static reason => new Progress.Failed(Error.New(reason))),
        }.Styled(picture: Picture(workspace, entry));

    internal static Item<QueuedRender> Entry(Workspace workspace, QueuedRender entry)
        => Proof(workspace, entry) with {
            Actions = [
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Stand"), held => Stand(workspace, held)),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, entry.Active ? "Strip.Omit" : "Strip.Include"),
                    held => Changed(workspace.Document, held.Id, Wording.Write(LocalText.Culture, held.Active ? "Strip.Omit" : "Strip.Include"),
                        current => current with { Active = !current.Active })),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Size"), held => Asked(workspace, held, SizeField(workspace),
                    next => Wording.Write(LocalText.Culture, "Undo.View.Size", ("view", held.Label),
                        ("size", SizeOf(next.Size, CameraRows.PlannedCameras(workspace)(next)))))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.CustomSize"), held => (held.Size switch {
                            RenderSize.Fixed { Pixels: var pixels } => IO.pure(pixels),
                            RenderSize.Viewport => held.SourceCamera(workspace.Document).Map(static view => view.Pixels),
                        }).Bind(initial => FinishingPanel.Interface.Ask(workspace.Document, new Question<Size>(Wording.Write(LocalText.Culture, "Views.CustomSize"), initial,
                            new Group<Size>(
                                Dimension(Wording.Write(LocalText.Culture, "Views.Width"), static size => size.Width, static (size, width) => size with { Width = width }),
                                Dimension(Wording.Write(LocalText.Culture, "Views.Height"), static size => size.Height, static (size, height) => size with { Height = height }))) {
                            Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")),
                        }, pixels => {
                            RenderSize size = new RenderSize.Fixed(pixels);
                            return Changed(workspace.Document, held.Id, Wording.Write(LocalText.Culture, "Undo.View.Size", ("view", held.Label), ("size", SizeOf(size))),
                                current => current with { Size = size });
                        }))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Formats"), held => Formatted(workspace, held)),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Subject"), held => Subjects(workspace, held).Bind(subjects =>
                    Chosen(workspace, "Views.Subject", held.Subject, subjects, area => Subject(held, area), area => Changed(workspace.Document, held.Id,
                        Wording.Write(LocalText.Culture, "Undo.View.Subject", ("view", held.Label)), current => current with { Subject = area })))) with {
                    Shown = static held => held is { Size: RenderSize.Fixed, View: not RenderView.Snapshot },
                },
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Clay"), held => Asked(workspace, held, "Views.Clay", static item => item.Clay, new Clay())) with {
                    Help = Wording.Write(LocalText.Culture, "Views.ClayHint"),
                },
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Quality"), held => RenderQuality.Of(workspace.Document)
                    .Bind(quality => Asked(workspace, held, "Views.Quality", static item => item.Quality, quality))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Environment"), held => EnvironmentFor(workspace, held)),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Sun"), held => RenderSettingsSource
                    .Read(workspace.Document, static settings => settings.Sun, static sun => Fin.Succ(SunSite.Moment(sun)))
                    .Bind(moment => Asked(workspace, held, "Views.Sun", static item => item.Sun, moment))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Overscan"), held => Asked(workspace, held, Row.Of(static (QueuedRender item) => item.Overscan),
                    static _ => Wording.Write(LocalText.Culture, "Views.Overscan"))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Series"), held => held.Series.Map(series => series.Moves ? CameraMotion.Timed(workspace, held, series)
                               : FinishingPanel.Interface.Ask(workspace.Document, new Question<AnimationSeries>(Wording.Write(LocalText.Culture,
                                   "Views.Series"), series, Group.Derived<AnimationSeries>()) {
                                   Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")),
                               }, next => Changed(workspace.Document, held.Id, Wording.Write(LocalText.Culture, "Views.Series"), current => current with { Series = Some(next) })))
                           .IfNone(() => CameraMotion.Add(workspace, Some(held)))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Look"), held =>
                    Chosen(workspace, "Views.Look", held.Look,
                           [None, .. workspace.Looks.Stacks.Map(static look => Some(look.Id))],
                           id => new Item<Option<Guid>>(id.Match(
                               Some: key => workspace.Looks.FindStack(key).Map(static look => look.DisplayName(LocalText.Culture))
                                   .IfNone(static () => Wording.Write(LocalText.Culture, "Views.UnavailableLook")),
                               None: static () => Wording.Write(LocalText.Culture, "Views.DocumentLook"))),
                           id => Changed(workspace.Document, held.Id,
                               id.Bind(workspace.Looks.FindStack).Map(look => Wording.Write(LocalText.Culture, "Undo.View.Look",
                                       ("view", held.Label), ("look", look.DisplayName(LocalText.Culture))))
                                   .IfNone(Wording.Write(LocalText.Culture, "Undo.View.DocLook", ("view", held.Label))),
                               current => current with { Look = id }))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Duplicate"), held =>
                    from added in Edited(workspace.Document, Wording.Write(LocalText.Culture, "Undo.View.Added", ("view", held.Label)), queue => queue.Duplicated(held.Id))
                    from queue in ViewList.Read(workspace.Document)
                    from selected in queue.Entries.At(queue.Entries.TakeWhile(entry => entry.Id != held.Id).Count + 1).Map(copy => Select(workspace, copy)).IfNone(unitIO)
                    select unit),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.Remove"),
                    held => Edited(workspace.Document, Wording.Write(LocalText.Culture, "Undo.View.Removed", ("view", held.Label)), queue => queue.Removed(held.Id))),
                Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Views.RenderAgain"), held => QueueRun.Act(workspace.Document, new RunAct.RenderView(held))),
            ],
        };

    internal static Field<QueuedRender, RenderSize> SizeField(Workspace workspace) {
        Func<QueuedRender, Option<CameraView>> camera = CameraRows.PlannedCameras(workspace);
        Seq<(RenderSize Size, string Label)> papers = FrameRatio.Regional(FrameRatio.RegionOf(LocalText.Culture))
            .Map(static paper => (Size: (RenderSize)paper.RenderSize, Label: Wording.Write(LocalText.Culture, "Views.PaperSize", ("sheet", paper.Size.Name)))).Strict();
        return new Field<QueuedRender, RenderSize>(Property.Of(static (QueuedRender held) => held.Size) with {
            Domain = entry => new Domain<RenderSize>.Offered(entry.Size.Cons(
                PixelsOf(entry.Size, camera(entry)).Filter(static pixels => pixels.Width > 0 && pixels.Height > 0)
                    .ToSeq().Bind(pixels => FrameRatio.Presets((double)pixels.Width / pixels.Height).Map<RenderSize>(static size => size))
                    + workspace.Queue.Sizes + papers.Map(static paper => paper.Size)).Distinct()),
        }) {
            Face = (entry, value) => new Item<RenderSize>(papers.Find(paper => paper.Size == value).Map(static paper => paper.Label)
                .IfNone(() => SizeOf(value, camera(entry)))),
        }.Styled(control: ControlKind.Menu);
    }

    // --- [FORMATS]

    private static IO<Seq<Option<UnitRect>>> Subjects(Workspace workspace, QueuedRender entry)
        => entry.View is RenderView.Snapshot ? IO.pure(Seq(Option<UnitRect>.None)) : workspace.View.Region.Filter(_ => workspace.View.Entry == Some(entry.Id))
            .Traverse(area => entry.SourceArea(workspace.Document, area)).As()
            .Map(marked => toSeq(Seq(marked, entry.Subject).Filter(static area => area.IsSome).Add(Some(UnitRect.Unit)).Add(None).Distinct()).Strict());

    private static Item<Option<UnitRect>> Subject(QueuedRender entry, Option<UnitRect> area)
        => new(Wording.Write(LocalText.Culture, area.IsNone ? "Views.SubjectNone" : area == Some(UnitRect.Unit) ? "Views.SubjectWhole"
            : area == entry.Subject ? "Views.SubjectKept" : "Views.SubjectMarked"));

    private static IO<Unit> Formatted(Workspace workspace, QueuedRender entry)
        => from camera in entry.Camera(workspace.Document, 0)
           from subjects in Subjects(workspace, entry)
           let size = entry.Size is RenderSize.Fixed stated ? stated : new RenderSize.Fixed(camera.Pixels)
           from asked in FinishingPanel.Interface.Ask(workspace.Document,
               new Question<Formats>(Wording.Write(LocalText.Culture, "Views.Formats"), new Formats([], subjects[0]), new Group<Formats>([
                   .. FrameRatio.Formats.Map<Row<Formats>>(static ratio => Row.Of<Formats, bool>(ratio.Title(LocalText.Culture), held => Some(held.Ratios.Exists(kept => kept == ratio)),
                       (held, taken) => held with { Ratios = taken ? held.Ratios.Add(ratio) : held.Ratios.Filter(kept => kept != ratio).Strict() })),
                   PanelLayout.ChoiceField<Formats, Option<UnitRect>>("Views.Subject", static held => held.Subject, static (held, area) => held with { Subject = area }, subjects,
                       area => Subject(entry, area)),
               ])) { Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")) },
               formats => when(!formats.Ratios.IsEmpty, Edited(workspace.Document, Wording.Write(LocalText.Culture, "Undo.View.Formats", ("view", entry.Label)),
                   views => views.Inserted(entry.Id, formats.Ratios.Map(ratio => entry with {
                       Name = Some(Wording.Write(LocalText.Culture, "Views.FormatOf", ("view", entry.Label), ("format", ratio.Title(LocalText.Culture)))),
                       Size = size with { Pixels = FrameRatio.Within(int.Max(size.Pixels.Width, size.Pixels.Height), ratio.AspectAt(size.Pixels)) },
                       Subject = formats.Subject,
                   }).Strict()))).As())
           select asked;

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

    internal static string SizeOf(RenderSize size, Option<CameraView> camera = default)
        => PixelsOf(size, camera).Map(pixels => Wording.Write(LocalText.Culture, "Views.PixelSize", ("w", pixels.Width), ("h",
            pixels.Height))).IfNone(Wording.Write(LocalText.Culture, "Views.Viewport"));

    private static IO<Unit> Asked<T>(Workspace workspace, QueuedRender entry, Field<QueuedRender, T> field, Func<QueuedRender, string> commit) where T : notnull
        => FinishingPanel.Interface.Ask(workspace.Document,
            new Question<QueuedRender>(field.Member.Name, entry, new Group<QueuedRender>(field)) { Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")) },
            next => Changed(workspace.Document, entry.Id, commit(next), current => field.Member.Read(next)
                .ToFin(Fault.Of(FinishingReason.Missing, field.Member.Name)).Bind(value => field.Member.Written(current, value))));

    private static IO<Unit> Asked<T>(Workspace workspace, QueuedRender entry, string key, Expression<Func<QueuedRender, Option<T>>> part, T initial) where T : notnull {
        string title = Wording.Write(LocalText.Culture, key);
        Property<QueuedRender, Option<T>> member = Property.Of(part);
        return FinishingPanel.Interface.Ask(workspace.Document, new Question<QueuedRender>(title, entry, new Group<QueuedRender>([
            new Field<QueuedRender, bool>(member.Mapped(static held => held.IsSome,
                enabled => Conversions.Present(enabled, member.Read(entry).Flatten().IfNone(initial)))),
            .. Group.Derived<T>().Map(fields => fields.Under<QueuedRender>(
                held => member.Read(held).Flatten(), (held, value) => member.Written(held, Some(value))))])) {
            Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")),
        }, next => Changed(workspace.Document, entry.Id, title, current => member.Written(current, member.Read(next).Flatten())));
    }

    private static IO<Unit> EnvironmentFor(Workspace workspace, QueuedRender entry)
        => from held in Contents.Rows(workspace.Document, RenderContentKind.Environment)
           let names = toHashMap(held.Map(static content => (content.Id, content.Name)))
           from chosen in Chosen(workspace, "Views.Environment", entry.Environment, [None, .. held.Map(static content => Some(content.Id))],
               id => new Item<Option<Guid>>(id.Match(
                   Some: key => names.Find(key).IfNone(static () => Wording.Write(LocalText.Culture, "Views.UnavailableEnvironment")),
                   None: static () => Wording.Write(LocalText.Culture, "Views.DocumentEnvironment"))),
               id => Changed(workspace.Document, entry.Id, Wording.Write(LocalText.Culture, "Views.Environment"), current => current with { Environment = id }))
           select chosen;

    private static IO<Unit> Renamed(Workspace workspace, QueuedRender entry, Edit<string> edit)
        => when(edit.Phase == EditPhase.Commit, IO.lift(edit.From(Some(entry.Label)).Map(static name => name.Trim()))
            .Bind(name => Changed(workspace.Document, entry.Id, Wording.Write(LocalText.Culture, "Undo.View.Renamed", ("after", name)),
                current => current with { Name = Conversions.Present(name) }))).As();

    internal static IO<Unit> Changed(RhinoDoc doc, Guid id, string commit, Func<QueuedRender, Fin<QueuedRender>> change)
        => Edited(doc, commit, queue => queue.Entries.Find(entry => entry.Id == id)
            .ToFin(Fault.Of(FinishingReason.Missing, id)).Bind(change).Map(queue.Replaced));

    internal static IO<Unit> Edited(RhinoDoc doc, string commit, Func<ViewList, Fin<ViewList>> change) => ViewList.Of(doc).Write(new Commit<ViewList>(commit, change));

    internal static CollectionView<QueuedRender> Listed(Form<Workspace> form, Items<Workspace, QueuedRender> rows,
        Func<QueuedRender, Item<QueuedRender>> face, Arrangement.List layout, Option<Guid> selected, Func<QueuedRender, IO<Unit>> select, Option<Func<QueuedRender, IO<Unit>>> open = default) {
        Bound<Seq<QueuedRender>> values = rows.Member.In(form.State);
        return new CollectionView<QueuedRender>(values, face, static entry => PanelInterface.KeyOf(entry.Id)) {
            Arrangement = layout,
            Find = form.Filter, Hover = form.State.Hovered,
            Ordered = rows.Ordered, Removable = rows.Removable,
            Activated = open || Some(select),
            Renamed = from workspace in form.State.Targets.Head
                      from edit in rows.Renamed
                      select par(edit, workspace),
        }.WithSelection(selected.Map(PanelInterface.KeyOf), select);
    }

    internal static Option<Guid> EntryId(Key key)
        => (key is Key.Path path ? path.Segments.Head : Some(key)).Bind(static segment => PanelInterface.IdOf(segment).ToOption());

    internal static string Clock(Instant instant) => Wording.FormatClock(instant, DarkroomPlugIn.Zone, LocalText.Culture);

    internal static string Span(NodaTime.Duration duration) => Wording.FormatSpan(duration, LocalText.Culture);

    // --- [ADDITION]

    internal static IO<Unit> Added(Workspace workspace)
        => from native in AnimationSequence.Read(workspace.Document)
               | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<AnimationSequence>.None))
           let options = Additions(workspace, native)
           from added in Chosen(workspace, "AddView.Open", options[0], options,
               static option => new Item<(string Name, Option<string> Note, IO<Unit> Run)>(option.Name) { Note = option.Note }, static option => option.Run)
           select added;

    private static Seq<(string Name, Option<string> Note, IO<Unit> Run)> Additions(Workspace workspace, Option<AnimationSequence> native) => [
        (Wording.Write(LocalText.Culture, "Camera.SaveCurrent"), None, SavedCamera(workspace, new ViewportTarget.Active(), None)),
        (Wording.Write(LocalText.Culture, "AddView.PlaceCamera"), None, CameraNavigation.Start(workspace.Document, "AddView.PlaceCamera",
                from stopped in CameraNavigation.Stop(workspace.Document)
                from placed in CameraMotion.Picking(workspace.Document,
                    from location in PickedCameraPoint(workspace.Document, "AddView.CameraLocation")
                    from camera in new CameraSource.Port(location.Source).Read(workspace.Document)
                    from target in PickedCameraPoint(workspace.Document, "AddView.CameraTarget", Some(location.Point), Some(camera))
                    from aimed in IO.lift(camera.Aimed(location.Point, target.Point))
                    select (location.Source, Camera: aimed))
                from saved in SavedCamera(workspace, placed.Source, Some(placed.Camera))
                select saved)),
        (Wording.Write(LocalText.Culture, "Camera.AddMotion"), None, CameraMotion.Add(workspace, None)),
        .. workspace.Queue.Offered.Map(view => (CameraRows.Source(view), Option<string>.None,
            from id in QueuedRender.Identify(workspace.Document, view)
            from entry in ViewList.Add(workspace.Document, QueuedRender.Of(view) with { SourceId = id })
            from selected in Select(workspace, entry)
            select unit)),
        .. native.Map(sequence => (Wording.Write(LocalText.Culture, sequence.Kind switch {
            AnimationKind.Sun { Window.CaptureType: Rhino.DocObjects.AnimationProperties.CaptureTypes.DaySunStudy } => "AddView.Sun",
            AnimationKind.Sun => "AddView.SeasonalSun",
            AnimationKind.Turntable or AnimationKind.Orbit => "AddView.Turntable",
            AnimationKind.CameraAndTarget => "AddView.Path",
            AnimationKind.Flythrough => "AddView.FlyThrough",
            AnimationKind.Keyframes => "Camera.Connect",
        }), Some(sequence.Kind is AnimationKind.Sun { Window: var window }
            ? Wording.Write(LocalText.Culture, "AddView.SunRange", ("start", window.Start.ToString("g", LocalText.Culture)), ("end", window.End.ToString("g", LocalText.Culture)))
            : Wording.Write(LocalText.Culture, "AddView.Frames", ("count", sequence.Frames))),
            ViewList.AddedAnimation(workspace.Document, sequence, QueuedRender.Of(new RenderView.Active())).Bind(entry => Select(workspace, entry)))).ToSeq(),
    ];

    private static IO<(ViewportTarget Source, Point3d Point)> PickedCameraPoint(RhinoDoc doc, string prompt, Option<Point3d> start = default,
        Option<CameraView> camera = default) {
        PointRequest request = new() { Base = start, Guide = new() { Elevator = ElevatorMode.FromPlane } };
        PointRequest aimed = (from opening in camera from eye in start select request.Previewed(move =>
            opening.Aimed(eye, move.At).ToOption().Map(CameraGuides.Frustum).IfNone(Widget.Empty))).IfNone(request);
        return Prompt.Of(Wording.Write(LocalText.Culture, prompt), aimed, pick => Viewports.With(doc,
            pick.View.Map(static view => view.Viewport).IfNone(static () => new ViewportTarget.Active()), row =>
            IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport) == Space.Model && pick.Point.IsValid
                   && start.ForAll(origin => origin.DistanceTo(pick.Point) > doc.ModelAbsoluteTolerance), RhinoReason.Invalid, pick.Point)
                .Map(_ => (row.Target, pick.Point))))).Ask(doc);
    }

    internal static IO<Unit> SavedCamera(Workspace workspace, ViewportTarget source, Option<CameraView> camera, Option<AnimationSeries> series = default)
        => from stopped in CameraNavigation.Stop(workspace.Document)
           from named in NamedViews.Table.Entries(workspace.Document).OnMainThread
           let basis = Wording.Write(LocalText.Culture, camera.IsSome ? "AddView.CameraName" : "AddView.ThisCamera")
           from name in IO.lift(StateName.Validated(NextName(named, basis)))
           let entry = QueuedRender.Of(new RenderView.Named(name)) with { Series = series }
           let label = Wording.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label))
           let view = new NamedViewState(name) { Source = source, Camera = camera }
           from committed in Commits.Commit(workspace.Document, label,
               from namedView in NamedStates.Apply(workspace.Document, [view])
               from id in QueuedRender.Identify(workspace.Document, entry.View)
               from added in Edited(workspace.Document, label, queue => queue.Added(entry with { SourceId = id }))
               select added, echo: true)
           from selected in Select(workspace, entry)
           select unit;

    internal static string NextName(Seq<NamedEntry> named, string basis)
        => Enumerable.InfiniteSequence(2, 1).Select(index => string.Create(LocalText.Culture, $"{basis} {index}")).Prepend(basis)
            .First(name => !named.Exists(entry => NamedViews.Table.Comparer.Equals(entry.Name, name)));

    internal static IO<Unit> Chosen<T>(Workspace workspace, string message, T initial, Seq<T> options, Func<T, Item<T>> face, Func<T, IO<Unit>> accepted)
        where T : notnull
        => FinishingPanel.Interface.Ask(workspace.Document, PanelLayout.Choices(message, initial, options, face), accepted);

    // --- [NAVIGATION]

    internal static IO<Unit> Stand(Workspace workspace, QueuedRender entry, Option<int> frame = default, bool showViewport = false)
        => CameraNavigation.Navigate(workspace.Document,
            from state in Workspace.ViewOf(workspace.Document).Read
            from queue in ViewList.Of(workspace.Document).Read
            let view = state.Head.IfNone(workspace.View)
            let historical = !showViewport && (workspace.Walking || workspace.ShowsSheet || workspace.Run.Running || workspace.Run.Paused)
            let queued = queue.Head.Bind(held => held.Entries.Find(found => found.Id == entry.Id))
            let run = workspace.Run.Entries.Find(found => found.Id == entry.Id)
            from current in IO.lift((historical ? run || queued : queued || run).ToFin(Fault.Of(FinishingReason.Missing, entry.Id)))
            let moment = Moment(view, current, frame)
            from print in historical ? Printed(workspace, current.Id, moment).Bind(LocatedPrint)
                : IO.pure(Option<(KeptGeneration Kept, Option<CameraView> Camera)>.None)
            from pictured in print.Traverse(stored => IO.lift(workspace.Run.Grade(current, workspace.Looks, workspace.Stack))
                .Map(grade => (stored.Kept, Grade: grade))).As()
            from camera in print.Bind(static stored => stored.Camera).Match(Some: IO.pure, None: () => current.Camera(workspace.Document, moment))
            from stood in Land(workspace.Document, camera, workspace.Picture.LiveViewport)
            from selected in Workspace.Write(workspace.Document, held => Located(workspace, held, current, moment, pictured) with {
                ShowViewport = print.IsNone && (showViewport || held.ShowViewport),
            })
            select unit);

    internal static IO<Unit> Stand(RhinoDoc doc, CameraView camera)
        => CameraNavigation.Navigate(doc, Land(doc, camera), background: false);

    internal static IO<Unit> Land(RhinoDoc doc, CameraView camera, Option<Guid> viewport = default)
        => (from shown in FinishingPanel.Interface.Show(doc)
            from look in shown.Session.Observed
            from port in Viewports.With(doc, viewport.Map<ViewportTarget>(static id => new ViewportTarget.Id(id)).IfNone(static () => new ViewportTarget.Active()),
                static row => IO.pure((row.Target, Redraw: new Redraw.View(row.View))))
            let target = port.Target
            let timing = PanelInterface.Move
            from here in new CameraSource.Port(target).Read(doc)
            from destination in IO.lift(camera.In(here.Unit).Sized(here.Pixels))
            from moved in destination.SameProjection(here) ? unitIO : look.Theme.Motion == MotionLevel.Full
                ? new CameraMove(target, destination, timing.Length,
                    share => timing.Easing.At(Fraction.Clamped((float)share)).Map(static at => at.Progress).IfNone(share),
                    port.Redraw) { Clock = DarkroomPlugIn.Clock }.Drive(doc).Bind(static motion => motion.Completed)
                : destination.Write(doc, target, port.Redraw).Map(unit)
            select unit).Bracket().OnMainThread;

    internal static IO<Unit> Select(Workspace workspace, QueuedRender entry)
        => CameraNavigation.Stop(workspace.Document) >> Workspace.Write(workspace.Document, view => Positioned(view, entry, Moment(view, entry, None)));

    private static WorkspaceView Positioned(WorkspaceView view, QueuedRender entry, int moment)
        => view with {
            Entry = Some(entry.Id),
            Moment = moment,
            PinnedPrints = [],
            PinnedGrade = None,
            CameraFrame = Conversions.Present(entry.Series.Exists(static series => series.Moves), (Entry: entry.Id, Frame: moment)),
        };

    internal static WorkspaceView Located(Workspace workspace, WorkspaceView view, QueuedRender entry, int moment, Option<(KeptGeneration Kept, EffectChain Grade)> print)
        => print.Fold(Positioned(view, entry, moment), (next, stored) => next with {
            PinnedPrints = workspace.Run.Committed.Find(entry.Id).IfNone([]).AddOrUpdate(moment, stored.Kept),
            PinnedGrade = Some(stored.Grade),
        });

    private static int Moment(WorkspaceView view, QueuedRender entry, Option<int> frame)
        => int.Clamp((frame || view.Entry.Filter(id => id == entry.Id).Map(_ => view.Moment)).IfNone(0), 0, int.Max(0, entry.Frames - 1));

    // --- [PICTURES]

    internal static ItemPicture.Live Picture(Workspace workspace, QueuedRender entry)
        => new((workspace.Stack, workspace.Looks, workspace.View.Preview, entry, workspace.Run.ProgressOf(entry.Id),
            Moment: workspace.View.Entry == Some(entry.Id) ? workspace.View.Moment : 0,
            Revision: workspace.Picture.SourceId == entry.Id ? workspace.Picture.Revision : 0L, Kept: KeptFrames.Revision(entry.Id)),
            size => RenderPicture.Entry(PictureCache.Of(workspace.Document), workspace, entry,
                workspace.View.Preview.Filter(static preview => preview is not PicturePreview.Layer).Map(preview => preview.Applied(workspace.Stack)), size));

    internal static IO<Option<KeptGeneration>> Printed(Workspace workspace, Guid entry, int moment)
        => workspace.Run.Work.IsNone ? KeptFrames.At(entry, moment) : IO.pure(workspace.Run.Generation(entry, moment));

    internal static IO<Option<(KeptGeneration Kept, Option<CameraView> Camera)>> LocatedPrint(Option<KeptGeneration> generation)
        => generation.Traverse(kept => KeptFrames.Metadata(kept, KeptSize.Picture).Map(metadata => metadata.Map(found => (Kept: kept, found.Camera))))
            .As().Map(static found => found.Flatten());
}
