using System.ComponentModel;
using System.Linq.Expressions;
using Darkroom.Grading;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Panels;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Darkroom.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraMotion {
    internal static AnimationSeries With(this AnimationSeries series, AnimationKind kind) => series with { Sequence = series.Sequence.With(kind) };

    internal static Option<MotionPath> Path(this AnimationSeries series, bool target) => series.Sequence.Kind.Paths().Find(path => path.Target == target);

    // --- [SETTINGS]

    internal static Seq<Property<AnimationSeries>> Timing => [Property.Of(static (AnimationSeries series) => series.Sequence.Frames), Property.Of(static (AnimationSeries series) => series.Rate)];

    [Description("What a person sets on a move itself, beside its paths and timing. The panel, the command and a macro read it here")]
    internal static Seq<Property<AnimationSeries>> Settings(AnimationKind kind) {
        return kind switch {
            AnimationKind.Keyframes => [Of(static (AnimationKind.Keyframes keys) => keys.Interpolation)],
            AnimationKind.Orbit => [Of(static (AnimationKind.Orbit orbit) => orbit.Sweep)],
            AnimationKind.Flythrough => [Row.Of<AnimationSeries, double>("Look Ahead",
                static series => series.Sequence.Kind is AnimationKind.Flythrough flight ? Some(flight.LookAhead.IfNone(1d / series.Count)) : None,
                static (series, share) => series.With(series.Sequence.Kind is AnimationKind.Flythrough flight ? flight with { LookAhead = Some(share), RecordedTargets = None } : series.Sequence.Kind),
                static _ => new Domain<double>.Measured(Scale.Percent.Within(0.01d, 0.99d))).Member],
            AnimationKind.CameraAndTarget or AnimationKind.Turntable or AnimationKind.Sun => [],
        };

        static Property<AnimationSeries> Of<TKind, T>(Expression<Func<TKind, T>> member) where TKind : AnimationKind where T : notnull
            => Property.Of(member).Under<AnimationKind>(static held => held is TKind own ? Some(own) : None, static (_, next) => Fin.Succ<AnimationKind>(next))
                .Under(Property.Of(static (AnimationSeries series) => series.Sequence.Kind));
    }

    [Description("What a person sets on one path of a move, beside its points and the ground below it")]
    internal static Seq<Property<AnimationSeries>> Settings(MotionPath path, LengthUnit unit) {
        return [
            .. path.Path is CameraPath.AboveGround ? Seq(
                Walked(nameof(CameraPath.AboveGround.Height), static walk => walk.Height, static (walk, height) => walk with { Height = height }),
                Walked(nameof(CameraPath.AboveGround.Stride), static walk => walk.Stride, static (walk, stride) => walk with { Stride = stride })) : [],
            .. path.Drawn() is CameraPath.FromPoints { Timed: false, Points.Count: > 1 } ? Seq(Setting(nameof(CameraPath.FromPoints.Smooth),
                static held => held.Drawn() is CameraPath.FromPoints drawn ? Some(drawn.Smooth) : None,
                static (held, smooth) => held.Drawn() is CameraPath.FromPoints drawn ? Some(held.Redrawn(drawn with { Smooth = smooth })) : None, new Domain<bool>.Any())) : [],
        ];

        Property<AnimationSeries> Walked(string name, Func<CameraPath.AboveGround, double> read, Func<CameraPath.AboveGround, double, CameraPath> write)
            => Setting(name, held => held.Path is CameraPath.AboveGround walk ? Some(Quantities.From(read(walk), unit)) : None,
                (held, length) => held.Path is CameraPath.AboveGround walk ? Some(held.Replaced(write(walk, Quantities.As(length, unit)))) : None,
                new Domain<UnitsNet.Length>.Measured(Scale.Length.Above(new Limit(0d) { Excluded = true })));

        Property<AnimationSeries> Setting<T>(string name, Func<MotionPath, Option<T>> read, Func<MotionPath, T, Option<AnimationKind>> write, Domain<T> domain) where T : notnull
            => Row.Of<AnimationSeries, T>(name, series => series.Path(path.Target).Bind(read),
                (series, value) => series.Path(path.Target).Bind(held => write(held, value)).Map(series.With).ToFin(Fault.Of(RhinoReason.Missing, name)),
                _ => domain, new Key.Named(path.Target ? $"Target{name}" : name)).Member;
    }

    [Description("What a person does to a move in one step, each where the move allows it")]
    internal static Seq<(string Name, Func<AnimationKind, Option<AnimationKind>> Change)> Steps { get; } = [
        ("One Frame Ahead", static kind => kind is AnimationKind.Flythrough { LookAhead.IsSome: true } flight ? Some<AnimationKind>(flight with { LookAhead = None }) : None),
        ("Reverse Orbit", static kind => kind is AnimationKind.Orbit orbit ? Some<AnimationKind>(orbit with { Sweep = -orbit.Sweep }) : None),
    ];

    internal static Seq<(string Name, Func<MotionPath, Option<AnimationKind>> Change)> PathSteps { get; } = [
        ("Reverse", static path => path.Drawn() is CameraPath.FromPoints { Points.Count: 1 } ? None : Some(path.Replaced(path.Path.ReversedPath()))),
        ("Leave Ground", static path => path.Path is CameraPath.AboveGround walk ? Some(path.Replaced(walk.Plan)) : None),
    ];

    // --- [CREATION]

    internal static IO<Unit> Add(Workspace workspace, Option<QueuedRender> existing) {
        RhinoDoc doc = workspace.Document;
        QueuedRender entry = existing.IfNone(static () => QueuedRender.Of(new RenderView.Active()));
        return CameraNavigation.Start(doc, "Camera.AddMotion",
            from method in Offered<AnimationKind>(doc, "Camera.AddMotion", [
                ("AddView.Turntable", entry.Camera(doc).Bind(camera => IO.lift<AnimationKind>(() =>
                    new AnimationKind.Orbit(camera.In(doc.ModelUnits).Target, Vector3d.ZAxis, double.Tau)).OnMainThread)),
                ("Camera.Connect", Connected(workspace, entry.SourceId)),
                ("AddView.FlyThrough", Rail(doc, target: false).Map<AnimationKind>(static path => new AnimationKind.Flythrough(path))),
                ("Camera.AimAlongPath", from eye in Rail(doc, target: false)
                                        from aim in Rail(doc, target: true)
                                        select (AnimationKind)new AnimationKind.CameraAndTarget(eye, aim)),
            ])
            from stopped in CameraNavigation.Stop(doc)
            from authored in method
            from camera in entry.Camera(doc)
            from nativeFrames in use(Calls.Of(() => doc.AnimationProperties)).Map(static held => held.FrameCount).Bracket().OnMainThread
            let sequence = new AnimationSequence(authored, entry.Series.Map(static series => series.Count).IfNone(nativeFrames > 1 ? nativeFrames : 96),
                None, None, None, AnimationQuality.Rendered).With(authored)
            let series = entry.Series.Map(held => held with { Sequence = sequence }).IfNone(() => new AnimationSeries(sequence))
            from saved in existing.IsSome ? Changed(workspace, entry, series, Some(camera))
                : Validated(doc, entry, camera, series) >> ViewRows.SavedCamera(workspace, ViewportTarget.Active, Some(camera), Some(series))
            select saved);
    }

    internal static IO<T> Answered<T>(RhinoDoc doc, Question<T> question) where T : notnull
        => FinishingPanel.Interface.Show(doc).Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(static answer => answer.Match(Some: IO.pure, None: static () => IO.fail<T>(Errors.Cancelled)));

    private static IO<IO<T>> Offered<T>(RhinoDoc doc, string key, Seq<(string Caption, IO<T> Work)> choices)
        => Answered(doc, PanelLayout.Choices(key, choices[0], choices, static choice => new Item<(string Caption, IO<T> Work)>(Wording.Write(LocalText.Culture, choice.Caption))))
            .Map(static choice => choice.Work);

    private static IO<AnimationKind> Connected(Workspace workspace, Option<Guid> source) {
        Seq<Guid> views = CameraRows.NamedViews(workspace);
        return from enough in IO.lift(Fault.Unless(!views.IsEmpty, RhinoReason.Missing, Wording.Write(LocalText.Culture, "Camera.NeedNamedView")))
               let first = source.Filter(id => views.Exists(view => view == id)).IfNone(() => views[0])
               from pair in Answered(workspace.Document, new Question<(Guid Start, Guid End)>(Wording.Write(LocalText.Culture, "Camera.Connect"),
                   (first, views.Find(id => id != first).IfNone(first)), new Group<(Guid Start, Guid End)>(
                   Stop("Camera.FirstView", static pair => pair.Start, static (pair, id) => (id, pair.End)),
                   Stop("Camera.LastView", static pair => pair.End, static (pair, id) => (pair.Start, id)))) {
                   Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")),
               })
               select (AnimationKind)new AnimationKind.Keyframes([new CameraCue(pair.Start), new CameraCue(pair.End)]);

        Field<(Guid Start, Guid End), Guid> Stop(string key, Func<(Guid Start, Guid End), Guid> read, Func<(Guid Start, Guid End), Guid, (Guid Start, Guid End)> write)
            => PanelLayout.ChoiceField(key, read, write, views, id => new Item<Guid>(CameraRows.NameOf(workspace, id)));
    }

    // --- [PICKING]

    internal static IO<CameraPath> Rail(RhinoDoc doc, bool target)
        => Offered<CameraPath>(doc, target ? "Camera.TargetPath" : "Camera.EyePath", [
               ("Camera.DrawPath", Prompt.Of(Wording.Write(LocalText.Culture, target ? "Camera.DrawAimRail" : "Camera.DrawEyeRail"),
                   StockRequest.Polyline(static getter => getter.MinPointCount = 2), polyline => Viewports.With(doc, ViewportTarget.Active, row => IO.lift(() =>
                       Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && polyline.IsValid, RhinoReason.Invalid, Wording.Write(LocalText.Culture, "Camera.ModelPath"))
                           .Map<CameraPath>(_ => new CameraPath.FromPoints(toSeq(polyline.IsClosed ? polyline.Take(polyline.Count - 1) : polyline)) { Smooth = true, Closed = polyline.IsClosed })))).Ask(doc)),
               ("Camera.LinkCurve", Prompt.Of(Wording.Write(LocalText.Culture, target ? "Camera.ChooseAimRail" : "Camera.ChooseRail"),
                   new ObjectRequest(ObjectType.Curve) {
                       PreSelect = true, DeselectAllBeforePostSelect = false,
                       Filter = Some<GetObjectGeometryFilter>(static (owner, geometry, _) => owner is CurveObject
                           && owner.Attributes.Space is ActiveSpace.ModelSpace && geometry is Curve),
                   }, static picks => IO.lift(Fault.Unless(picks.Count is 1, RhinoReason.Mismatched, (ObjectType.Curve, picks.Count))
                       .Map<CameraPath>(_ => new CameraPath.FromCurve(picks[0].ObjectId)))).Ask(doc)),
               .. target ? Seq<(string Caption, IO<CameraPath> Work)>(("Camera.AimPoint",
                   Point(doc, "AddView.CameraTarget", new PointRequest()).Map<CameraPath>(static point => new CameraPath.FromPoints([point])))) : [],
           ]).Bind(pick => Picking(doc, pick));

    internal static IO<CameraPath> Walk(RhinoDoc doc, CameraPath path)
        => Picking(doc, Prompt.Of(Wording.Write(LocalText.Culture, "Camera.PickGround"),
            new ObjectRequest(ObjectType.Surface | ObjectType.Brep | ObjectType.Extrusion | ObjectType.SubD | ObjectType.Mesh) { End = new SelectionEnd.OnEnter() }).Ask(doc))
            .Map(static picks => picks.Map(static pick => pick.ObjectId).Distinct().Strict())
            .Bind(ground => IO.lift<CameraPath>(() => path is CameraPath.AboveGround walk ? walk with { Ground = ground } : new CameraPath.AboveGround(path, ground,
                Quantities.As(UnitsNet.Length.FromMeters(1.65d), doc.ModelUnits), Quantities.As(UnitsNet.Length.FromMeters(0.75d), doc.ModelUnits))).OnMainThread);

    internal static IO<Point3d> Point(RhinoDoc doc, string prompt, PointRequest request)
        => Prompt.Of(Wording.Write(LocalText.Culture, prompt), request with { Guide = new() { Elevator = ElevatorMode.FromPlane } }, pick =>
            Viewports.With(doc, pick.View.Map<ViewportTarget>(static view => view.Viewport).IfNone(static () => ViewportTarget.Active), row => IO.lift(() =>
                Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && pick.Point.IsValid, RhinoReason.Invalid, pick.Point).Map(_ => pick.Point)))).Ask(doc);

    internal static IO<T> Picking<T>(RhinoDoc doc, IO<T> pick)
        => Workspace.PickingCamera(doc, MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> pick);

    internal static IO<Unit> EditGrips(RhinoDoc doc, CameraPath.FromCurve path)
        => IO.lift(() => path.Find(doc).Bind(curve => Fault.Unless(curve.EnableEditPointGrips() || curve.EnableGrips(Guid.Empty), RhinoReason.Declined, path.CurveId)).Map(_ => {
            RhinoApp.SetFocusToMainWindow(doc);
            doc.Views.Redraw();
            return unit;
        })).OnMainThread;

    // --- [SOURCES]

    internal static IO<Unit> Edited(RhinoDoc doc, Guid id, string message, Func<QueuedRender, Fin<QueuedRender>> update)
        => CameraNavigation.Stop(doc) >> ViewRows.Changed(doc, id, Wording.Write(LocalText.Culture, message), update)
            >> Workspace.Write(doc, view => view.Entry == Some(id) ? view with { CameraFrame = None, Moment = 0, PinnedPrints = [], PinnedGrade = None } : view);

    internal static IO<Unit> Stilled(RhinoDoc doc, Guid id) => Edited(doc, id, "Camera.RemoveMotion", static held => held with { Series = None });

    internal static IO<Unit> Linked(RhinoDoc doc, QueuedRender entry, RenderView source, Option<Guid> id)
        => from stopped in CameraNavigation.Stop(doc)
           from exists in source.Exists(doc).OnMainThread
           from available in IO.lift(Fault.Unless(exists, FinishingReason.Missing, CameraRows.Source(source)))
           from known in QueuedRender.Identify(doc, source)
           from matching in IO.lift(Fault.Unless(id == known, FinishingReason.Missing, CameraRows.Source(source)))
           from opening in FollowsViewport(source) && entry.Series.Exists(static series => series.Moves)
               ? (entry with { View = source, SourceId = id }).SourceCamera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
           from linked in Edited(doc, entry.Id, "Camera.Link", held => Unchanged(held, entry)
               .Map(_ => held with { View = source, SourceId = id, Series = held.Series.Map(series => series with { Opening = opening }) }))
           select linked;

    internal static IO<Unit> Frozen(RhinoDoc doc, QueuedRender entry)
        => from stopped in CameraNavigation.Stop(doc)
           from camera in entry.Camera(doc)
           from named in NamedViewState.Table.Rows(doc)
           let name = ViewRows.NextName(named, entry.Label)
           let source = new RenderView.Named(name)
           from saved in Commits.Commit(doc, Wording.Write(LocalText.Culture, "Camera.Freeze"),
               from written in new NamedViewState(name) { Camera = camera }.Save(doc)
               from id in QueuedRender.Identify(doc, source)
               from linked in Edited(doc, entry.Id, "Camera.Freeze", held => held with {
                   View = source,
                   SourceId = id,
                   Name = Some(held.Label),
                   Framing = held.Series.Exists(static series => series.Sequence.Kind is AnimationKind.Keyframes) ? held.Framing : None,
                   Series = held.Series.Map(static series => series with { Opening = None }),
               })
               select linked, echo: true)
           select unit;

    internal static bool FollowsViewport(RenderView view) => view is RenderView.Active or RenderView.Specific;

    private static Fin<Unit> Unchanged(QueuedRender held, QueuedRender entry)
        => Fault.Unless(held.Series == entry.Series && held.View == entry.View && held.SourceId == entry.SourceId && held.Framing == entry.Framing, RhinoReason.Mismatched, entry.Label);

    // --- [EDITS]

    [Description("The move of a view, for an editor that shows it and writes each change as one undo step")]
    internal static StateSource<AnimationSeries> Of(RhinoDoc doc, Guid entry) {
        IO<(Workspace Workspace, QueuedRender Entry, AnimationSeries Series)> held =
            from workspace in Workspace.Read(doc)
            from view in IO.lift(workspace.Queue.Entries.Find(found => found.Id == entry).ToFin(Fault.Of(FinishingReason.Missing, entry)))
            from series in IO.lift(view.Series.ToFin(Fault.Of(FinishingReason.NoAnimation, view.Label)))
            select (workspace, view, series);
        return StateSource.Of(held.Map(static row => row.Series), ViewList.Of(doc).Changed, commit =>
            held.Bind(row => IO.lift(commit.Change(row.Series)).Bind(next => Changed(row.Workspace, row.Entry, next))));
    }

    internal static IO<Unit> Timed(Workspace workspace, QueuedRender entry, AnimationSeries series)
        => FinishingPanel.Interface.Ask(workspace.Document, new Question<AnimationSeries>(Wording.Write(LocalText.Culture, "Camera.Timing"), series,
            new Group<AnimationSeries>(Timing.Map(static Row<AnimationSeries> (setting) => Row.Of(setting))).Under(StateScope.Localized<AnimationSeries>(CameraRows.Words, LocalText.Culture))) {
            Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")),
        }, next => Changed(workspace, entry, next));

    internal static IO<Unit> Placed(Workspace workspace, QueuedRender entry, AnimationKind.Keyframes keys, params Seq<ScheduledCue> cues)
        => IO.lift(keys.Placed(toHashMap(cues.Map(static cue => (cue.Cue.Occurrence, cue.Frame))), entry.Frames))
            .Bind(placed => when(placed.Cues != keys.Cues, Changed(workspace, entry, placed)).As());

    internal static IO<Unit> Rebased(Workspace workspace, QueuedRender entry, AnimationSeries series)
        => from stopped in CameraNavigation.Stop(workspace.Document)
           from opening in entry.SourceCamera(workspace.Document)
           from changed in Changed(workspace, entry, series with { Opening = Some(opening) }, Some(opening))
           select changed;

    internal static IO<Unit> Changed(Workspace workspace, QueuedRender entry, AnimationKind kind)
        => IO.lift(entry.Series.ToFin(Fault.Of(FinishingReason.NoAnimation, entry.Label))).Bind(series => Changed(workspace, entry, series.With(kind)));

    internal static IO<Unit> Changed(Workspace workspace, QueuedRender entry, AnimationSeries series, Option<CameraView> current = default)
        => from stopped in CameraNavigation.Stop(workspace.Document)
           from original in FollowsViewport(entry.View) && series.Opening.IsNone && series.Moves
               ? entry.SourceCamera(workspace.Document).Map(Some) : IO.pure(series.Opening)
           from opening in current.Match(Some: IO.pure, None: () => entry.Camera(workspace.Document))
           let proposal = series with { Opening = original }
           from valid in Validated(workspace.Document, entry, opening, proposal)
           from saved in ViewRows.Changed(workspace.Document, entry.Id, Wording.Write(LocalText.Culture, "Camera.ChangeMotion"), held =>
               Unchanged(held, entry).Map(_ => held with { Series = Some(proposal) }))
           from presented in CameraNavigation.Retimed(workspace.Document, entry, proposal)
           select presented;

    private static IO<Unit> Validated(RhinoDoc doc, QueuedRender entry, CameraView camera, AnimationSeries series)
        => from motion in entry.Motion(doc, series, camera)
           let checks = int.Min(motion.Count, int.CreateChecked(double.Ceiling(Math.Tau / RhinoMath.DefaultAngleTolerance)))
           from valid in IO.lift(toSeq(Enumerable.Range(0, checks)).Traverse(index =>
               motion.Frame((int)((long)index * (motion.Count - 1) / int.Max(1, checks - 1))).Bind(entry.OutputCamera)).As())
           select unit;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class CameraCommands {
    private static Seq<Row<AnimationSeries>> Steps => [
        .. CameraMotion.Steps.Map(static step => Stepped(step.Name, step.Change)),
        .. Seq(false, true).Bind(static target => CameraMotion.PathSteps.Map(step => Stepped(target ? $"Target {step.Name}" : step.Name,
            kind => kind.Paths().Find(path => path.Target == target).Bind(step.Change)))),
    ];

    internal static CommandDefinition Camera { get; } = new("DarkroomCamera", static run => GradeCommands.Worked(run, "Command.Camera",
        ("Add", Workspace.Read(run.Document).Bind(static workspace => CameraMotion.Add(workspace, None))),
        ("Set", Moving(run, (_, entry, _) => run.Edit(Wording.Write(LocalText.Culture, "Command.Set"), CameraMotion.Of(run.Document, entry.Id), series => Settings(series, run.Document.ModelUnits), Steps))),
        ("Playback", run.Edit(Wording.Write(LocalText.Culture, "Command.Set"),
            Workspace.ViewOf(run.Document) with { Write = commit => CameraNavigation.Set(run.Document, view => commit.Change(view)) }, static _ => CameraNavigation.Settings)),
        ("Play", Moving(run, static (workspace, entry, series) =>
            Workspace.Write(workspace.Document, view => view with { Entry = Some(entry.Id) }) >> CameraNavigation.Play(workspace, entry, series))),
        ("Stop", CameraNavigation.Stop(run.Document)),
        ("Frame", Moving(run, (workspace, entry, series) => Entered(run, CameraNavigation.Standing(workspace, entry, series)))),
        ("Remove", Moving(run, static (workspace, entry, _) => CameraMotion.Stilled(workspace.Document, entry.Id))))) { Refusal = GradeCommands.Refused };

    private static Seq<Property<AnimationSeries>> Settings(AnimationSeries series, LengthUnit unit)
        => CameraMotion.Settings(series.Sequence.Kind) + series.Sequence.Kind.Paths().Bind(path => CameraMotion.Settings(path, unit)) + CameraMotion.Timing;

    private static Row<AnimationSeries> Stepped(string name, Func<AnimationKind, Option<AnimationKind>> change)
        => Row.Change<AnimationSeries>(name, series => change(series.Sequence.Kind).Map(series.With).ToFin(Fault.Of(RhinoReason.Unsupported, name))) with {
            Shown = series => change(series.Sequence.Kind).IsSome,
        };

    private static IO<Unit> Entered<T>(CommandRun run, Bound<T> value) where T : notnull
        => run.Ask(value.Name, new ValueRequest<T>(value.Domain) { Default = value.Value }).Bind(entered => value.Write(EditPhase.Commit, entered.Value));

    private static IO<Unit> Moving(CommandRun run, Func<Workspace, QueuedRender, AnimationSeries, IO<Unit>> act)
        => from workspace in Workspace.Read(run.Document)
           from chosen in GradeCommands.Chosen(run.Document, "Command.WhichMove", workspace.Queue.Entries.Choose(static entry =>
               entry.Series.Filter(static series => series.Moves).Map(series => (Entry: entry, Series: series))).Strict(), static row => row.Entry.Label)
           from acted in act(workspace, chosen.Entry, chosen.Series)
           select acted;
}
