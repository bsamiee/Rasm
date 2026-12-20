using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Darkroom.Queue;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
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
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.UI;

namespace Darkroom.Interface;

internal sealed record CameraPlayback(Guid Entry, EnvIO Scope, CameraTrack Track) {
    internal TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

    internal Atom<int> Presented { get; } = Atom(-1);

    internal Option<CameraView> Camera => Presented.Value is >= 0 and var frame ? Track.Frame(frame).ToOption() : None;
}

internal static class CameraRows {
    private sealed class Visit : IDisposable {
        internal CancellationTokenSource Cancelled { get; } = new();
        internal TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public void Dispose() => Cancelled.Dispose();
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Option<Visit>>> s_navigation = [];

    private enum MotionKind { Orbit, Keyframes, Flythrough, CameraAndTarget }
    private enum RailKind { Pick, Draw, Point }
    private sealed record KeyPair(Guid Start, Guid End);
    private sealed record TimelineCue(Guid View, int Frame, int Ordinal);
    private sealed record RailBinding(AnimationPath Path, Func<AnimationPath, AnimationKind> Replace);

    internal static View Section(DarkroomState room, QueuedRender entry) {
        RhinoDoc doc = room.Document;
        Option<Queue.Series> motion = entry.Series.Filter(static series => series.Moves);
        Option<CameraPlayback> preview = room.View.CameraPlayback.Filter(play => play.Entry == entry.Id);
        (Option<Guid> Id, RenderView View) current = (entry.SourceId, entry.View);
        Option<CameraView> lens = PlannedCamera(room, entry);
        Seq<View> edits = [
            ViewRows.Setting(Word("Camera.Source"), current, room.Queue.Sources, source =>
                room.Queue.Sources.Exists(available => available == source) ? Source(source.View)
                : DarkroomWords.Write(LocalText.Culture, "Camera.SourceMissing", ("name", Source(source.View))),
                source => Linked(doc, entry, source.View, source.Id)),
            .. lens.Map(camera => Framing(room, entry, camera)).ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, [
                Button("Camera.Freeze", Saved(room, entry)),
                .. entry.Framing.Map(_ => Button("Camera.ResetLens", Edited(doc, entry.Id, "Camera.ResetLens",
                    static held => held with { Framing = None }))).ToSeq(),
            ]) { Gap = Gap.Inner },
            Button(entry.Series.IsSome ? "Camera.ChangeMotion" : "Camera.AddMotion", Motion(room, Some(entry))),
            .. motion.Map(series => new View.Flex(PhysicalAxis.Vertical, [
                .. Conversions.Present(ViewportSource(entry.View), Button("Camera.Rebase", Start(doc, "Camera.Rebase",
                    from stopped in Stop(doc)
                    from opening in entry.SourceCamera(doc)
                    from changed in ChangedMotion(room, entry, series with { Opening = Some(opening) }, Some(opening))
                    select changed))).ToSeq(),
                .. MotionRows(room, entry, series),
                Frame(room, entry, series, preview),
                .. preview.Match(
                    Some: lease => Seq<View>(new View.Flex(PhysicalAxis.Horizontal,
                        Button("Camera.Pause", Start(doc, "Camera.Pause", Paused(doc, entry, lease))),
                        Button("Camera.Stop", Stop(doc))) { Gap = Gap.Inner }),
                    None: () => Seq<View>(
                        ViewRows.Setting(Word("Camera.Playback"), room.View.CameraLoop, toSeq(Enum.GetValues<CameraLoop>()), LoopName,
                            loop => DarkroomState.Write(doc, view => view with { CameraLoop = loop })),
                        Button("Camera.Play", Play(room, entry, series)))),
                .. TimingRows(room, entry, series),
                Button("Camera.RemoveMotion", Edited(doc, entry.Id, "Camera.RemoveMotion", static held => held with { Series = None })),
            ]) { Gap = Gap.Inner }).ToSeq(),
        ];
        return ViewRows.Section(Word("Camera.Title"), edits,
            motion.Map<View>(series => new View.Text(DarkroomWords.Write(LocalText.Culture, "Camera.Length",
                ("duration", CueFormat.Write(s_cueTime, series.Duration.TotalSeconds)), ("rate", series.Rate))) { Role = TypeRole.Note }));
    }

    internal static string Source(RenderView source)
        => source switch {
            RenderView.Active => Word("Camera.Active"),
            RenderView.Specific { Viewport: var name } => DarkroomWords.Write(LocalText.Culture, "Camera.Viewport", ("name", name)),
            RenderView.Named { View: var name } => DarkroomWords.Write(LocalText.Culture, "Camera.Named", ("name", name)),
            RenderView.Snapshot { State: var name } => DarkroomWords.Write(LocalText.Culture, "Camera.Snapshot", ("name", name)),
        };

    internal static Option<CameraView> PlannedCamera(DarkroomState room, QueuedRender entry)
        => KeyPlanSnapshot.Held(room).Bind(plan => plan.Cameras.Find(camera => camera.Entry == Some(entry.Id))).Map(static camera => camera.Camera)
            || room.Picture.LiveCamera.Filter(_ => entry.View is RenderView.Active && entry.Opening.IsNone);

    internal static string Projection(CameraView camera)
        => Word(camera.Pose.Lens switch {
            CameraLens.Parallel => "Camera.Parallel",
            CameraLens.Perspective => "Camera.Perspective",
            CameraLens.TwoPoint => "Camera.TwoPoint",
        });

    internal static Widget Frustum(CameraView camera)
        => camera.Frustum(new Interval(0d, camera.TargetDepth)).Map(static frustum =>
            new Widget(new WidgetPart(frustum.Edges.Map<Primitive>(static line => new Primitive.Path((ScalarPoint)line.From, (ScalarPoint)line.To))) {
                Role = WidgetRole.Guide,
                Style = new WidgetStyle { OccludedOpacity = 1d },
            })).IfFail(Widget.Empty);

    internal static Widget RailHandles(WidgetState<DarkroomState> state, QueuedRender entry, bool guides) {
        return Monoid.combine(Seq<bool>([false, true]).Choose(target => EntryPath(entry, target).Map(path => Draw(path, target))));

        Widget Draw(AnimationPath.FromPoints path, bool target) {
            string title = Word(target ? "Camera.TargetPath" : "Camera.EyePath");
            Key rail = new Key.Named(target ? "Camera.TargetPath" : "Camera.EyePath").Under(DarkroomInterface.KeyOf(entry.Id));
            int count = path.Points.Count;
            bool closed = count > 2 && path.Points[0] == path.Points[^1];
            Seq<Bound<Point3d>> points = path.Points.Take(closed ? count - 1 : count).Map((_, index) => {
                string label = DarkroomWords.Write(LocalText.Culture, "Camera.Point", ("index", index + 1));
                return state.Of(new Property<DarkroomState, Point3d>(new Key.Ordinal((uint)index).Under(rail), $"{title} · {label}",
                    room => room.Chosen.Filter(held => held.Id == entry.Id).Bind(held => EntryPath(held, target)).Bind(held => held.Points.At(index))) {
                    Write = Some<Func<DarkroomState, Point3d, Fin<DarkroomState>>>((room, position) => Moved(room, entry.Id, target, index, position,
                        state.Units.Tolerances.Absolute)),
                });
            }).Strict();
            return Monoid.combine(points.Map(point => (Widget)Handles.Point(point).Gripped(grip => grip with {
                Style = grip.Style with {
                    Point = target ? Rhino.Display.PointStyle.ControlPoint : Rhino.Display.PointStyle.RoundControlPoint,
                    Reveal = WidgetReveal.Always,
                    OccludedOpacity = 0.65d,
                },
                Tooltip = point.Name,
            }))) + (guides && points.Count > 1 ? new Widget(RailStroke(points.Map(static point => (ScalarPoint)point), target, closed)) : Widget.Empty);
        }
    }

    private static Fin<DarkroomState> Moved(DarkroomState room, Guid entry, bool target, int index, Point3d position, double tolerance)
        => from selected in room.Chosen.Filter(held => held.Id == entry && room.View.CameraPlayback.IsNone)
               .ToFin(Fault.Of(DarkroomReason.Missing, entry))
           from series in selected.Series.ToFin(Fault.Of(DarkroomReason.NoAnimation, entry))
           from rail in RailAt(series.Sequence.Kind, target).ToFin(Fault.Of(RhinoReason.Missing, entry))
           from prior in Optional(rail.Path as AnimationPath.FromPoints).ToFin(Fault.Of(RhinoReason.Mismatched, entry))
           from moved in prior.Moved(index, position, tolerance)
           select room with {
               Queue = room.Queue.Replaced(selected with { Series = Some(series with { Sequence = series.Sequence with { Kind = rail.Replace(moved) } }) }),
               View = room.View with { PinnedPrints = [], PinnedGrade = None },
           };

    private static Option<AnimationPath.FromPoints> EntryPath(QueuedRender entry, bool target)
        => entry.Series.Bind(series => RailAt(series.Sequence.Kind, target)).Bind(static rail => Optional(rail.Path as AnimationPath.FromPoints));

    private static Option<RailBinding> RailAt(AnimationKind kind, bool target)
        => (kind, target) switch {
            (AnimationKind.Flythrough flight, false) => Some(new RailBinding(flight.Path, path => flight with { Path = path, RecordedTargets = None })),
            (AnimationKind.CameraAndTarget pair, false) => Some(new RailBinding(pair.Camera, path => pair with { Camera = path })),
            (AnimationKind.CameraAndTarget pair, true) => Some(new RailBinding(pair.Target, path => pair with { Target = path })),
            (AnimationKind.Flythrough, true) or (AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.Keyframes or AnimationKind.Sun, _) => None,
        };

    private static View.Layers Button(string key, IO<Unit> run) => ViewRows.Button(Word(key), Some(run));

    private static string Word(string key) => DarkroomWords.Write(LocalText.Culture, key);

    private static IO<Unit> Edited(RhinoDoc doc, Guid id, string message, Func<QueuedRender, QueuedRender> update)
        => Stop(doc) >> RenderQueue.Of(doc).Write(new Commit<RenderQueue>(Word(message), queue =>
            queue.Entries.Find(entry => entry.Id == id).ToFin(Fault.Of(DarkroomReason.Missing, id)).Map(entry => queue.Replaced(update(entry)))))
            >> ClearedFrame(doc, id);

    private static IO<Unit> ClearedFrame(RhinoDoc doc, Guid id)
        => DarkroomState.Write(doc, view => view.Entry == Some(id)
            ? view with { CameraFrame = None, Moment = 0, PinnedPrints = [], PinnedGrade = None } : view);

    private static IO<Unit> Linked(RhinoDoc doc, QueuedRender entry, RenderView source, Option<Guid> id)
        => from stopped in Stop(doc)
           from exists in source.Exists(doc).OnMainThread
           from available in IO.lift(Fault.Unless(exists, DarkroomReason.Missing, Source(source)))
           from known in QueuedRender.Identify(doc, source)
           from matching in IO.lift(Fault.Unless(id == known, DarkroomReason.Missing, Source(source)))
           let next = entry with { View = source, SourceId = id }
           from opening in ViewportSource(source) && entry.Series.Exists(static series => series.Moves)
               ? next.SourceCamera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
           from linked in RenderQueue.Of(doc).Write(new Commit<RenderQueue>(Word("Camera.Link"), queue =>
               queue.Entries.Find(held => held.Id == entry.Id && held.View == entry.View && held.SourceId == entry.SourceId && held.Series == entry.Series)
                   .ToFin(Fault.Of(RhinoReason.Mismatched, entry.Label)).Map(held => queue.Replaced(held with {
                       View = source,
                       SourceId = id,
                       Series = held.Series.Map(series => series with { Opening = opening }),
                   }))))
           from reset in ClearedFrame(doc, entry.Id)
           select unit;

    private static bool ViewportSource(RenderView view) => view is RenderView.Active or RenderView.Specific;

    private static IO<Unit> Saved(DarkroomState room, QueuedRender entry)
        => from stopped in Stop(room.Document)
           from camera in entry.Camera(room.Document)
           from named in NamedViews.Table.Entries(room.Document).OnMainThread
           from name in IO.lift(StateName.Validated(ViewRows.NextName(named, entry.Label)))
           let source = new RenderView.Named(name)
           from saved in Commits.Commit(room.Document, Word("Camera.Freeze"),
               from written in NamedStates.Apply(room.Document, [new NamedCameraState(name, camera)])
               from id in QueuedRender.Identify(room.Document, source)
               from linked in Edited(room.Document, entry.Id, "Camera.Freeze", held => held with {
                   View = source,
                   SourceId = id,
                   Name = Some(held.Label),
                   Framing = held.Series.Exists(static series => series.Sequence.Kind is AnimationKind.Keyframes) ? held.Framing : None,
                   Series = held.Series.Map(static series => series with { Opening = None }),
               })
               select linked, echo: true)
           select unit;

    private static View Framing(DarkroomState room, QueuedRender entry, CameraView camera)
        => camera.HorizontalFieldOfView.Match(
            Some: angle => Number(entry, "Camera.FieldOfView", angle, Scale.Angle.Within(double.BitIncrement(0d), double.BitDecrement(Math.PI)),
                radians => Lens(room.Document, entry, camera, new CameraFraming.FieldOfView(radians))),
            None: () => Number(entry, "Camera.Width", camera.HorizontalWidth,
                new Scale(new Notation.Number { Suffix = $" {camera.Unit.DisplaySymbol}" }).Above(double.BitIncrement(0d)),
                width => Lens(room.Document, entry, camera, new CameraFraming.Width(width, camera.Unit))));

    private static View Number<T>(QueuedRender entry, string key, T value, Scale scale, Func<T, IO<Unit>> write, Option<Key> location = default) where T : notnull {
        Bound<T> field = new(new Key.Named(key).Under(location.IfNone(() => DarkroomInterface.KeyOf(entry.Id))), Word(key), Some(value), edit =>
            edit.Phase == EditPhase.Commit ? IO.lift(edit.Change(value)).Bind(write) : unitIO) {
            Settable = true, Domain = new Domain<T>.Measured(scale),
        };
        return ViewRows.Line(Word(key), new Bar<T>(field) { Form = ControlForm.Scrub });
    }

    private static IO<Unit> Lens(RhinoDoc doc, QueuedRender entry, CameraView camera, CameraFraming framing)
        => IO.lift(framing.Apply(camera)).Bind(_ => Edited(doc, entry.Id, "Camera.EditLens", held => held with { Framing = Some(framing) }));

    internal static IO<Unit> Motion(DarkroomState room, Option<QueuedRender> existing)
        => Start(room.Document, "Camera.AddMotion",
            from method in Choice(room.Document, "Camera.AddMotion", MotionKind.Orbit,
                [MotionKind.Orbit, MotionKind.Keyframes, MotionKind.Flythrough, MotionKind.CameraAndTarget], static method => new Item<MotionKind>(Word(method switch {
                    MotionKind.Orbit => "AddView.Turntable",
                    MotionKind.Keyframes => "Camera.Connect",
                    MotionKind.Flythrough => "AddView.FlyThrough",
                    MotionKind.CameraAndTarget => "Camera.AimAlongPath",
                })))
            from stopped in Stop(room.Document)
            let entry = existing.IfNone(() => QueuedRender.Of(new RenderView.Active()))
            from camera in entry.Camera(room.Document)
            from authored in method switch {
                MotionKind.Orbit => IO.lift<AnimationKind>(() =>
                    new AnimationKind.Orbit(camera.In(room.Document.ModelUnits).Pose.Target, Vector3d.ZAxis, double.Tau)).OnMainThread,
                MotionKind.Keyframes => Connect(room.Document, entry.SourceId).Map<AnimationKind>(static keys => keys),
                MotionKind.Flythrough => Rail(room.Document, target: false).Map<AnimationKind>(static path => new AnimationKind.Flythrough(path)),
                MotionKind.CameraAndTarget =>
                    from eye in Rail(room.Document, target: false)
                    from aim in Rail(room.Document, target: true)
                    select (AnimationKind)new AnimationKind.CameraAndTarget(eye, aim),
            }
            from nativeFrames in use(Calls.Of(() => room.Document.AnimationProperties))
                .Map(static held => held.FrameCount).Bracket().OnMainThread
            let inherited = entry.Series
            let sequence = new AnimationSequence(authored, int.Max(MinimumFrames(authored), inherited.Map(static series => series.Count)
                .IfNone(nativeFrames > 1 ? nativeFrames : 96)), "", None, None, AnimationQuality.Rendered)
            let series = inherited.Map(value => value with { Sequence = sequence }).IfNone(() => new Queue.Series(sequence))
            from saved in existing.IsSome ? ChangedMotion(room, entry, series, Some(camera))
                : Validated(room.Document, entry, camera, series).Bind(_ => ViewRows.SavedCamera(room,
                    new ViewportTarget.Active(), Some(camera), Some(series)))
            select saved);

    internal static IO<Unit> Start(RhinoDoc doc, string message, IO<Unit> work)
        => IO.lift(() => ignore(Session.StartAsync(
            (work | @catch(static error => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(), static _ => unitIO)
                  | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => new Notice.Toast(doc,
                      new ViewportSet.One(new ViewportTarget.Active()), error.Message).Show().Map(unit))).Bracket(), Word(message))));

    private static IO<T> Answer<T>(RhinoDoc doc, Question<T> question) where T : notnull
        => DarkroomPanel.Interface.Show(doc).Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(answer => answer.Match(Some: IO.pure, None: () => IO.fail<T>(Errors.Cancelled)));

    private static IO<T> Choice<T>(RhinoDoc doc, string key, T initial, Seq<T> options, Func<T, Item<T>> face) where T : notnull
        => Answer(doc, Choices(key, initial, options, face));

    internal static Question<T> Choices<T>(string key, T initial, Seq<T> options, Func<T, Item<T>> face) where T : notnull
        => new(Word(key), initial,
            new Group<T>(ChoiceField<T, T>(key, static value => value, static (_, value) => value, options.Distinct(), face))) {
            Accept = Some(Word("Views.Apply")),
        };

    private static Field<TState, T> ChoiceField<TState, T>(string key, Func<TState, T> read,
        Func<TState, T, TState> write, Seq<T> options, Func<T, Item<T>> face)
        where TState : notnull where T : notnull
        => new(new Property<TState, T>(new Key.Named(key), Word(key), value => Some(read(value))) {
            Write = Some<Func<TState, T, Fin<TState>>>((value, choice) => write(value, choice)),
            Domain = _ => new Domain<T>.Offered(options),
        }) { Face = (_, choice) => face(choice), Control = ControlForm.Menu };

    private static Seq<(Guid Id, string Name)> Named(DarkroomState room)
        => room.Queue.Sources.Choose(static source => source.View is RenderView.Named { View: var name }
            ? source.Id.Map(id => (Id: id, Name: name)) : None).Strict();

    private static IO<AnimationKind.Keyframes> Connect(RhinoDoc doc, Option<Guid> source)
        => from rows in NamedViews.Table.Entries(doc).OnMainThread
           let names = rows.Choose(static row => row.Id.Map(id => (Id: id, row.Name))).Strict()
           from enough in IO.lift(Fault.Unless(names.Count >= 2, RhinoReason.Missing, Word("Camera.NeedTwoViews")))
           let first = source.Filter(id => names.Exists(name => name.Id == id)).IfNone(() => names[0].Id)
           let last = names.First(row => row.Id != first).Id
           let ids = names.Map(static row => row.Id).Strict()
           from pair in Answer(doc, new Question<KeyPair>(Word("Camera.Connect"), new(first, last), new Group<KeyPair>(
               ChoiceField<KeyPair, Guid>("Camera.FirstView", static pair => pair.Start, static (pair, id) => pair with { Start = id }, ids, id => NamedItem(names, id)),
               ChoiceField<KeyPair, Guid>("Camera.LastView", static pair => pair.End, static (pair, id) => pair with { End = id }, ids, id => NamedItem(names, id)))) {
               Accept = Some(Word("Views.Apply")),
           })
           from distinct in IO.lift(Fault.Unless(pair.Start != pair.End, RhinoReason.Mismatched, Word("Camera.NeedTwoViews")))
           select new AnimationKind.Keyframes([pair.Start, pair.End]);

    private static Item<Guid> NamedItem(Seq<(Guid Id, string Name)> names, Guid id)
        => new(names.Find(row => row.Id == id).Map(static row => row.Name).IfNone(() => Word("Camera.KeyMissing")));

    private static IO<AnimationPath> Rail(RhinoDoc doc, bool target)
        => from mode in Choice(doc, target ? "Camera.TargetPath" : "Camera.EyePath", RailKind.Draw,
               target ? [RailKind.Draw, RailKind.Pick, RailKind.Point] : [RailKind.Draw, RailKind.Pick],
               static kind => new Item<RailKind>(Word(kind switch {
                   RailKind.Draw => "Camera.DrawPath",
                   RailKind.Pick => "Camera.LinkCurve",
                   RailKind.Point => "Camera.AimPoint",
               })))
           from chosen in Picking(doc, mode switch {
               RailKind.Draw => Prompt.Of(Word(target ? "Camera.DrawAimRail" : "Camera.DrawEyeRail"), new PolylineRequest { MinimumPoints = Some(2) },
                   polyline => Viewports.With(doc, new ViewportTarget.Active(), row => IO.lift<AnimationPath>(() =>
                       Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && polyline.IsValid, RhinoReason.Invalid, Word("Camera.ModelPath"))
                           .Map<AnimationPath>(_ => new AnimationPath.FromPoints(toSeq(polyline)) { Smooth = true })))).Ask(doc),
               RailKind.Pick => Prompt.Of(Word(target ? "Camera.ChooseAimRail" : "Camera.ChooseRail"), new ObjectRequest(ObjectType.Curve) {
                   PreSelect = true,
                   DeselectAllBeforePostSelect = false,
                   Filter = Some<GetObjectGeometryFilter>(static (owner, geometry, _) => owner is CurveObject
                       && owner.Attributes.Space is ActiveSpace.ModelSpace && geometry is Curve),
               },
                   static picks => IO.lift(Fault.Unless(picks.Count is 1, RhinoReason.Mismatched, (ObjectType.Curve, picks.Count))
                       .Map<AnimationPath>(_ => new AnimationPath.FromCurve(picks[0].ObjectId)))).Ask(doc),
               RailKind.Point => Prompt.Of(Word("AddView.CameraTarget"), new PointRequest { Guide = new() { Elevator = ElevatorMode.FromPlane } },
                   pick => ModelPoint(doc, pick).Map<AnimationPath>(static point => new AnimationPath.FromPoints([point]))).Ask(doc),
           })
           select chosen;

    private static IO<Point3d> ModelPoint(RhinoDoc doc, PointPick pick)
        => Viewports.With(doc, pick.View.Map(static view => view.Viewport).IfNone(static () => new ViewportTarget.Active()), row =>
            IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && pick.Point.IsValid, RhinoReason.Invalid, pick.Point)
                .Map(_ => pick.Point)));

    internal static IO<T> Picking<T>(RhinoDoc doc, IO<T> pick)
        => DarkroomState.PickingCamera(doc, MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> pick);

    private static Seq<View> MotionRows(DarkroomState room, QueuedRender entry, Queue.Series series)
        => series.Sequence.Kind switch {
            AnimationKind.Keyframes keys => [
                ViewRows.Setting(Word("Camera.Interpolation"), keys.Interpolation, toSeq(Enum.GetValues<CameraInterpolation>()),
                    static kind => Word(kind switch {
                        CameraInterpolation.Spline => "Camera.InterpolationSpline",
                        CameraInterpolation.RelativePose => "Camera.InterpolationPose",
                    }),
                    kind => Start(room.Document, "Camera.Interpolation", ChangedKind(room, entry, keys with { Interpolation = kind }))),
                .. KeyRows(room, entry, series, keys),
            ],
            AnimationKind.Flythrough flight => [
                .. RailAt(flight, target: false).Map(rail => PathRow(room, entry, rail.Path, target: false, rail.Replace)).ToSeq(),
                new View.Flex(PhysicalAxis.Horizontal, [
                    Number(entry, "Camera.LookAhead", flight.LookAhead.IfNone(1d / series.Count),
                        Scale.Percent.Within(0.01d, 0.99d), share => ChangedKind(room, entry, flight with { LookAhead = Some(share), RecordedTargets = None })),
                    .. flight.LookAhead.Map(_ => Button("Camera.ResetLookAhead",
                        Start(room.Document, "Camera.ResetLookAhead", ChangedKind(room, entry, flight with { LookAhead = None })))).ToSeq(),
                ]) { Gap = Gap.Inner },
            ],
            AnimationKind.CameraAndTarget rails => Seq<bool>([false, true]).Choose(target => RailAt(rails, target)
                .Map(rail => PathRow(room, entry, rail.Path, target, rail.Replace))),
            AnimationKind.Orbit orbit => OrbitRows(room, entry, orbit),
            AnimationKind.Turntable => [new View.Text(Word("AddView.Turntable")) { Role = TypeRole.Note }],
            AnimationKind.Sun => [],
        };

    private static Seq<View> OrbitRows(DarkroomState room, QueuedRender entry, AnimationKind.Orbit orbit) {
        RhinoDoc doc = room.Document;
        IO<Unit> Changed(AnimationKind.Orbit next) => ChangedKind(room, entry, next);
        return [
            new View.Flex(PhysicalAxis.Horizontal,
                Button("Camera.OrbitPivot", Start(doc, "Camera.OrbitPivot", Picking(doc, Prompt.Of(Word("Camera.OrbitPivot"),
                    new PointRequest { Base = Some(orbit.Pivot), Guide = new() { Elevator = ElevatorMode.FromPlane } },
                    pick => ModelPoint(doc, pick)).Ask(doc)).Bind(point => Changed(orbit with { Pivot = point })))),
                Button("Camera.OrbitReverse", Start(doc, "Camera.OrbitReverse", Changed(orbit with { Sweep = -orbit.Sweep })))) { Gap = Gap.Inner },
            Number(entry, "Camera.OrbitSweep", orbit.Sweep, Scale.Angle.Within(-double.Tau, double.Tau), sweep => Changed(orbit with { Sweep = sweep })),
        ];
    }

    private static Seq<View> KeyRows(DarkroomState room, QueuedRender entry, Queue.Series series, AnimationKind.Keyframes keys) {
        RhinoDoc doc = room.Document;
        Seq<(Guid Id, string Name)> names = Named(room);
        Seq<Guid> choices = names.Map(static row => row.Id).Strict();
        Seq<(Guid View, CameraPacing Departure, Option<double> Station)> stops = keys.Cues();
        Option<Seq<int>> schedule = CameraTrack.Schedule(stops.Map(static cue => cue.Station), series.Count).ToOption();
        IO<Unit> Changed(Seq<(Guid View, CameraPacing Departure, Option<double> Station)> next)
            => ChangedKind(room, entry, keys.WithCues(next));
        IO<Guid> NamedChoice(Guid current, string key) => Choice(doc, key, current, choices, id => NamedItem(names, id));
        IO<Unit> Insertion(int index, string key) => NamedChoice(choices[0], key).Bind(next => {
            Seq<(Guid View, CameraPacing Departure, Option<double> Station)> adjusted = stops.Map((cue, at) => (cue.View, cue.Departure,
                Station: RemovalStation(cue.Station, index == stops.Count && at == index - 1)));
            return Changed(adjusted.Take(index).Add((next, CameraPacing.Linear, None)) + adjusted.Skip(index));
        });
        return [
            .. stops.Map(CueRow),
            ViewRows.Button(Word("Camera.AddView"), choices.Head.Map(_ => Start(doc, "Camera.AddView",
                Insertion(stops.Count, "Camera.AddView")))),
        ];

        static string Pace(CameraPacing pacing) => Word(pacing switch {
            CameraPacing.Linear => "Camera.PaceLinear",
            CameraPacing.EaseIn => "Camera.PaceIn",
            CameraPacing.EaseOut => "Camera.PaceOut",
            CameraPacing.EaseInOut => "Camera.PaceInOut",
            CameraPacing.Hold => "Camera.PaceHold",
        });

        View CueRow((Guid View, CameraPacing Departure, Option<double> Station) cue, int index) {
            int last = stops.Count - 1;
            string name = NamedItem(names, cue.View).Name;
            Key key = new Key.Ordinal((uint)index).Under(new Key.Named(nameof(KeyRows)).Under(DarkroomInterface.KeyOf(entry.Id)));
            Option<int> frame = schedule.Bind(frames => frames.At(index));
            string caption = frame.Map(at => CueCaption(name, at, series.Rate, "Camera.CueAt")).IfNone(name);
            Option<(int First, int Last)> interval = schedule.Filter(_ => index > 0 && index < last)
                .Map(frames => (First: frames[index - 1] + 1, Last: frames[index + 1] - 1)).Filter(bounds => bounds.First < bounds.Last);
            IO<Unit> Apply((Guid View, CameraPacing Departure, Option<double> Station) next) => Changed(stops.Take(index).Add(next) + stops.Skip(index + 1));
            IO<Unit> Move(int to) => Changed(stops.Map((held, at) => (at == index, at == to) switch {
                (true, false) => (stops[to].View, stops[to].Departure, held.Station),
                (false, true) => (cue.View, cue.Departure, held.Station),
                _ => held,
            }));
            Seq<(Guid View, CameraPacing Departure, Option<double> Station)> remaining = stops.Take(index) + stops.Skip(index + 1);
            return new View.Opening(new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 },
                new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, [
                    ViewRows.Button(Word("Views.Stand"), frame.Map(at => Navigate(doc, Sought(doc, entry, at))),
                        frame.Map(at => CueCaption(name, at, series.Rate, "Camera.VisitCue"))),
                    ViewRows.Setting(Word("Camera.ReplaceView"), cue.View, choices, id => NamedItem(names, id).Name,
                        id => Apply((id, cue.Departure, cue.Station))),
                    .. Conversions.Present(index < last, ViewRows.Setting(Word("Camera.Departure"), cue.Departure,
                        toSeq(Enum.GetValues<CameraPacing>()), Pace, pace => Apply((cue.View, pace, cue.Station)))).ToSeq(),
                    .. interval.Bind(bounds => frame.Map(at => Number(entry, "Camera.CueTime", at / series.Rate,
                        new Scale(s_cueTime).Within(bounds.First / series.Rate, bounds.Last / series.Rate),
                        seconds => Apply((cue.View, cue.Departure, Some(seconds * series.Rate / (series.Count - 1)))), Some(key)))).ToSeq(),
                    .. cue.Station.Map(_ => Button("Camera.CueAutoTime", Apply((cue.View, cue.Departure, None)))).ToSeq(),
                    new View.Flex(PhysicalAxis.Horizontal, [
                        .. index > 0 ? Seq(Button("Camera.MoveEarlier", Move(index - 1))) : [],
                        .. index < last ? Seq(Button("Camera.MoveLater", Move(index + 1))) : [],
                        ViewRows.Button(Word("Camera.AddCueAfter"), choices.Head.Map(_ => Start(doc, "Camera.AddCueAfter", Insertion(index + 1, "Camera.AddCueAfter")))),
                        .. Conversions.Present(stops.Count > 2, Button("Camera.RemovePoint", Changed(remaining.Map((held, at) =>
                            (held.View, held.Departure, RemovalStation(held.Station, at is 0 || at == remaining.Count - 1)))))).ToSeq(),
                    ]) { Gap = Gap.Inner },
                ]) { Gap = Gap.Inner })) {
                Key = key,
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = caption },
            };
        }
    }

    private static Option<double> RemovalStation(Option<double> station, bool terminal) => station.Filter(_ => !terminal);

    private static readonly Notation.Time s_cueTime = new(NodaTime.Duration.FromMilliseconds(1));
    private static QuantityFormat CueFormat => new(LocalText.Culture);

    internal static Func<Guid, int, string> CueLabels(DarkroomState room, QueuedRender entry, string key = "Camera.CueAt") {
        HashMap<Guid, string> names = toHashMap(Named(room));
        Option<double> rate = entry.Series.Map(static series => series.Rate);
        return (view, frame) => rate.Map(fps => CueCaption(names.Find(view).IfNone(() => Word("Camera.KeyMissing")), frame, fps, key))
            .IfNone(() => names.Find(view).IfNone(() => Word("Camera.KeyMissing")));
    }

    private static string CueCaption(string name, int frame, double rate, string key)
        => DarkroomWords.Write(LocalText.Culture, key, ("name", name), ("time", CueFormat.Write(s_cueTime, frame / rate)));

    internal static Widget CueStations(DarkroomState room, QueuedRender entry, Seq<KeyPlanCue> cues) {
        Func<Guid, int, string> label = CueLabels(room, entry);
        return new(cues.Map(cue => new WidgetPart(new Primitive.Grip(cue.Eye) { Marker = Some(GripUserInterfaceObjectShape.Square) }) {
            Role = room.View.CameraFrame.Exists(frame => frame.Entry == entry.Id && frame.Frame == cue.Frame) ? WidgetRole.Caught : WidgetRole.Tick,
            Input = new PartInput.Press(new StateEdit((_, _) => Seek(room.Document, entry, cue.Frame))) {
                Key = Some(CueKey(entry, cue)),
            },
            Tooltip = label(cue.View, cue.Frame),
            Style = new WidgetStyle { Reveal = WidgetReveal.Always, PickboxRadius = 8d, OccludedOpacity = 0.7d },
        }));
    }

    internal static Key CueKey(QueuedRender entry, KeyPlanCue cue)
        => new Key.Ordinal((uint)cue.Frame).Under(new Key.Named(nameof(KeyPlanCue)).Under(DarkroomInterface.KeyOf(entry.Id)));

    internal static Widget Traces(Seq<KeyPlanTrace> traces)
        => new(traces.Filter(static trace => trace.World.Count > 1).Map(static trace => {
            bool closed = trace.World.Count > 2 && trace.World[0] == trace.World[^1];
            return RailStroke(trace.World.Take(trace.World.Count - (closed ? 1 : 0)).Map(static point => (ScalarPoint)point), trace.Aim, closed);
        }));

    private static View PathRow(DarkroomState room, QueuedRender entry, AnimationPath path, bool target, Func<AnimationPath, AnimationKind> kind) {
        RhinoDoc doc = room.Document;
        string title = target ? "Camera.TargetPath" : "Camera.EyePath";
        IO<Unit> Changed(AnimationPath next) => ChangedKind(room, entry, kind(next));
        IO<Unit> EditLinked(AnimationPath.FromCurve path)
            => IO.lift(() => path.Find(doc).Bind(curve => Fault.Unless(curve.EnableEditPointGrips() || curve.EnableGrips(Guid.Empty),
                RhinoReason.Declined, path.CurveId)).Map(_ => {
                    RhinoApp.SetFocusToMainWindow(doc);
                    doc.Views.Redraw();
                    return unit;
                })).OnMainThread;

        return ViewRows.Section(Word(title), [
            new View.Text(path switch {
                AnimationPath.FromPoints { Points.Count: 1 } => Word("Camera.FixedPoint"),
                AnimationPath.FromPoints points => DarkroomWords.Write(LocalText.Culture, "Camera.PointCount", ("count", points.Points.Count)),
                AnimationPath.FromCurve => Word("Camera.LinkedCurve"),
                AnimationPath.FromSamples => Word("Camera.RecordedPath"),
            }) { Role = TypeRole.Note },
            new View.Flex(PhysicalAxis.Horizontal, [
                Button("Camera.ReplacePath", Start(doc, title, Rail(doc, target).Bind(Changed))),
                .. path is AnimationPath.FromPoints { Points.Count: 1 } ? [] : Seq(Button("Camera.ReversePath",
                    Start(doc, title, Changed(path.ReversedPath())))),
                .. path switch {
                    AnimationPath.FromPoints => Seq(Button("Camera.EditOnModel", ShowModel(room, entry))),
                    AnimationPath.FromCurve linked => Seq(Button("Camera.EditLinkedCurve",
                        Start(doc, "Camera.EditLinkedCurve", ShowModel(room, entry) >> EditLinked(linked)))),
                    AnimationPath.FromSamples => [],
                },
            ]) { Gap = Gap.Inner },
            .. path is AnimationPath.FromPoints { Points.Count: > 1 } drawn ? Seq<View>(
                ViewRows.Setting(Word("Camera.Interpolation"), drawn.Smooth, [false, true],
                    smooth => Word(smooth ? "Camera.PathSmooth" : "Camera.PathStraight"), smooth => Changed(drawn with { Smooth = smooth })),
                Points(room, entry, drawn, target, Changed)) : [],
        ], None);
    }

    private static IO<Unit> ShowModel(DarkroomState room, QueuedRender entry)
        => Stop(room.Document) >> DarkroomState.Write(room.Document, view => view with { Entry = Some(entry.Id), ShowViewport = true });

    private static View.Opening Points(DarkroomState room, QueuedRender entry, AnimationPath.FromPoints path, bool target, Func<AnimationPath, IO<Unit>> change) {
        Seq<Point3d> points = path.Points;
        int last = points.Count - 1;
        bool closed = points[0] == points[last];
        string rail = target ? "Camera.TargetPath" : "Camera.EyePath";
        return new View.Opening(new View.Text(Word("Camera.EditPoints")) { Role = TypeRole.Label },
            new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, points.Take(closed ? last : points.Count).Map((point, index) => {
                string label = DarkroomWords.Write(LocalText.Culture, "Camera.Point", ("index", index + 1));
                int slot = index + 1;
                AnimationPath.FromPoints inserted = path with { Points = points.Take(slot).Add(point) + points.Skip(slot) };
                IO<Unit> Place(string key, int at, AnimationPath.FromPoints proposed) {
                    Fin<AnimationPath.FromPoints> Moved(Point3d position) => proposed.Moved(at, position, room.Document.ModelAbsoluteTolerance);
                    return Start(room.Document, key, Picking(room.Document, Prompt.Of(Word("Camera.PlacePoint"), new PointRequest {
                        Base = Some(point), Guide = new() { Elevator = ElevatorMode.FromPlane },
                        Preview = Some<Func<PointMove, Widget>>(move => RailGuide(Moved(move.At).IfFail(proposed).Points, at, target)),
                    }, pick => ModelPoint(room.Document, pick).Bind(position => IO.lift(Moved(position).Map<AnimationPath>(static moved => moved)).OnMainThread))
                    .Ask(room.Document)).Bind(change));
                }

                return new View.Flex(PhysicalAxis.Horizontal, [
                    new View.Text(label) { Role = TypeRole.Note }.Stretched(PhysicalAxis.Horizontal),
                    Button("Camera.MovePoint", Place("Camera.MovePoint", index, path)),
                    .. Conversions.Present(index < last, Button("Camera.InsertPoint", Place("Camera.InsertPoint", slot, inserted))).ToSeq(),
                    .. Conversions.Present(closed ? index > 0 && last > 3 : last > 1, Button("Camera.RemovePoint",
                        Start(room.Document, "Camera.RemovePoint", change(path with { Points = points.Take(index) + points.Skip(index + 1) })))).ToSeq(),
                ]) { Gap = Gap.Inner };
            }).Map<View>(static row => row)) { Gap = Gap.Inner })) {
            Key = new Key.Named(nameof(Points)).Under(new Key.Named(rail).Under(DarkroomInterface.KeyOf(entry.Id))),
        };
    }

    private static Widget RailGuide(Seq<Point3d> points, int active, bool target) {
        bool closed = points.Count > 2 && points[0] == points[^1];
        return new([
            .. points.Count > 1 ? Seq(RailStroke(points.Take(points.Count - (closed ? 1 : 0)).Map(static point => (ScalarPoint)point), target, closed)) : [],
            new WidgetPart(new Primitive.Grip(points[active]) {
                Marker = target ? GripUserInterfaceObjectShape.Square : GripUserInterfaceObjectShape.Circle,
            }) { Role = WidgetRole.Caught },
        ]);
    }

    private static WidgetPart RailStroke(Seq<ScalarPoint> points, bool target, bool closed = false)
        => new(new Primitive.Path(points) { Closed = closed, End = closed || target ? DimensionStyle.ArrowType.None : DimensionStyle.ArrowType.OpenArrow }) {
            Role = target ? WidgetRole.Guide : WidgetRole.Rail,
            Style = new WidgetStyle { OccludedOpacity = 0.55d },
        };

    private static IO<Unit> ChangedKind(DarkroomState room, QueuedRender entry, AnimationKind kind)
        => IO.lift(entry.Series.ToFin(Fault.Of(DarkroomReason.NoAnimation, entry.Label)))
            .Bind(series => ChangedMotion(room, entry, series with {
                Sequence = series.Sequence with { Kind = kind, Frames = int.Max(MinimumFrames(kind), series.Count) },
            }));

    private static int MinimumFrames(AnimationKind kind)
        => kind is AnimationKind.Keyframes keys ? keys.Views.Count : 2;

    private static IO<Unit> Validated(RhinoDoc doc, QueuedRender entry, CameraView camera, Queue.Series series)
        => from track in entry.Track(doc, series, camera)
           let checks = int.Min(track.Count, int.CreateChecked(double.Ceiling(Math.Tau / RhinoMath.DefaultAngleTolerance)))
           from valid in IO.lift(toSeq(Enumerable.Range(0, checks)).Traverse(index =>
               track.Frame((int)((long)index * (track.Count - 1) / int.Max(1, checks - 1))).Bind(entry.OutputCamera)).As())
           select unit;

    private static IO<Unit> ChangedMotion(DarkroomState room, QueuedRender entry, Queue.Series series, Option<CameraView> current = default)
        => from stopped in Stop(room.Document)
           from original in ViewportSource(entry.View) && series.Opening.IsNone && series.Moves
               ? entry.SourceCamera(room.Document).Map(Some) : IO.pure(series.Opening)
           from opening in current.Match(Some: IO.pure, None: () => entry.Camera(room.Document))
           let proposal = series with { Opening = original }
           from valid in Validated(room.Document, entry, opening, proposal)
           from saved in RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(Word("Camera.ChangeMotion"), queue =>
               queue.Entries.Find(held => held.Id == entry.Id && held.Series == entry.Series && held.View == entry.View
                       && held.SourceId == entry.SourceId && held.Framing == entry.Framing)
                   .ToFin(Fault.Of(RhinoReason.Mismatched, entry.Label))
                   .Map(held => queue.Replaced(held with { Series = Some(proposal) }))))
           from reset in ClearedFrame(room.Document, entry.Id)
           select unit;

    private sealed record Timing([property: Range(2, int.MaxValue)] int Frames, [property: Range(1d, 240d)] double Rate);

    private static Seq<View> TimingRows(DarkroomState room, QueuedRender entry, Queue.Series series) => [
        Number(entry, "Camera.FrameCount", series.Count, Scale.Count.Within(MinimumFrames(series.Sequence.Kind), int.MaxValue),
            count => ChangedMotion(room, entry, series with { Sequence = series.Sequence with { Frames = count } })),
        Number(entry, "Camera.FrameRate", series.Rate, new Scale(new Notation.Number { Suffix = " fps" }).Within(1d, 240d),
            rate => ChangedMotion(room, entry, series with { Rate = rate })),
    ];

    internal static IO<Unit> Timed(DarkroomState room, QueuedRender entry, Queue.Series series)
        => Start(room.Document, "Camera.Timing",
            Answer(room.Document, new Question<Timing>(Word("Camera.Timing"), new Timing(series.Count, series.Rate),
                Rasm.Presentation.Interfaces.Group.Derived<Timing>()) { Accept = Some(Word("Views.Apply")) })
                .Bind(timing => ChangedMotion(room, entry, series with {
                    Rate = timing.Rate,
                    Sequence = series.Sequence with { Frames = timing.Frames },
                })));

    private static View.Flex Frame(DarkroomState room, QueuedRender entry, Queue.Series series, Option<CameraPlayback> preview) {
        bool playing = preview.IsSome;
        int frames = int.Max(1, series.Count);
        int at = (preview.Map(static lease => lease.Presented.Value).Filter(static frame => frame >= 0)
            || room.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(static held => held.Frame))
            .Map(frame => int.Clamp(frame, 0, frames - 1) + 1).IfNone(1);
        string caption = DarkroomWords.Write(LocalText.Culture, "Camera.FrameOf", ("frame", at), ("frames", frames));
        Bound<int> bound = new(new Key.Path([DarkroomInterface.KeyOf(entry.Id), new Key.Named("Camera.Frame")]), Word("Camera.Frame"), Some(at), edit =>
            when(!playing && edit.Phase == EditPhase.Commit, IO.lift(edit.Change(at)).Bind(frame => Seek(room.Document, entry, frame - 1))).As()) {
            Domain = new Domain<int>.Measured(Scale.Count.Within(1d, int.Max(2, frames))), Settable = !playing && frames > 1,
        };
        View head = series.Sequence.Kind is AnimationKind.Keyframes keys
            ? new View.Flex(PhysicalAxis.Vertical, new View.Text(caption) { Role = TypeRole.Note }, KeyTimeline(room, entry, keys, frames, bound, playing)) {
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal)
            : ViewRows.Line(caption, new Bar<int>(bound) { Filled = false, Ends = true }.Stretched(PhysicalAxis.Horizontal));
        return new View.Flex(PhysicalAxis.Vertical,
            head,
            new View.Flex(PhysicalAxis.Horizontal,
                ViewRows.Button(Word("Camera.PreviousFrame"), Conversions.Present(!playing && at > 1, Seek(room.Document, entry, at - 2))),
                ViewRows.Button(Word("Camera.NextFrame"), Conversions.Present(!playing && at < frames, Seek(room.Document, entry, at)))) { Gap = Gap.Inner }) { Gap = Gap.Inner };
    }

    private static Timeline<TimelineCue> KeyTimeline(DarkroomState room, QueuedRender entry, AnimationKind.Keyframes keys, int frames, Bound<int> playhead, bool playing) {
        Key key = new Key.Named(nameof(KeyTimeline)).Under(DarkroomInterface.KeyOf(entry.Id));
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(1f, int.Max(2, frames)).ThrowIfFail()));
        Seq<TimelineCue> cues = CameraTrack.Schedule(keys.Cues().Map(static cue => cue.Station), frames).ToOption()
            .Map(schedule => keys.Views.Zip(schedule).Map((cue, index) => new TimelineCue(cue.First, cue.Second, index)).Strict()).IfNone([]);
        Lane<TimelineCue> lane = new(key, "", cues) { Locked = true };
        Bound<Seq<Lane<TimelineCue>>> lanes = new(key, playhead.Name, Some(Seq(lane)), static _ => unitIO);
        Func<Guid, int, string> label = CueLabels(room, entry, "Camera.VisitCue");
        return new Timeline<TimelineCue>(plane, lanes, Identity,
            Lens<TimelineCue, Cue>.New(static cue => new Cue.Point(cue.Frame + 1f) { Role = StyleRole.Mark }, static _ => static cue => cue)) {
            Playhead = Some(playhead.Focused(static frame => Some((float)frame), (_, next) =>
                int.Clamp(int.CreateSaturating(float.Round(next, MidpointRounding.AwayFromZero)), 1, frames))),
            Face = Some<Func<TimelineCue, View>>(cue => {
                string name = label(cue.View, cue.Frame);
                return new View.Layers {
                    Key = Identity(cue),
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(8f)), new Sizing.Fixed(new Metric.Points(12f))),
                    Behavior = Behavior.None with {
                        Part = Conversions.Present<Part>(!playing, new Part.Press(_ => Seek(room.Document, entry, cue.Frame))),
                        Help = Some<View>(new View.Text(name) { Role = TypeRole.Note }),
                    },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name },
                };
            }),
            TrackHeight = Some<Metric>(new Metric.Points(18f)),
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };

        Key Identity(TimelineCue cue) => new Key.Ordinal((uint)cue.Ordinal).Under(key);
    }

    private static IO<Unit> Sought(RhinoDoc doc, QueuedRender entry, int frame)
        => from queue in RenderQueue.Of(doc).Read
           from current in IO.lift(queue.Head.Bind(held => held.Entries.Find(found => found.Id == entry.Id && found.Series == entry.Series))
               .ToFin(Fault.Of(RhinoReason.Mismatched, entry.Id)))
           from camera in current.Camera(doc, frame)
           from shown in CameraPlayer.Show(doc, new ViewportTarget.Active(), camera)
           from selected in DarkroomState.Write(doc, view => view with {
               Entry = Some(entry.Id),
               Moment = frame,
               CameraFrame = Some((entry.Id, frame)),
               ShowViewport = true,
               PinnedPrints = view.Entry == Some(entry.Id) ? view.PinnedPrints : [],
               PinnedGrade = view.PinnedGrade.Filter(_ => view.Entry == Some(entry.Id)),
           })
           select unit;

    internal static IO<Unit> Seek(RhinoDoc doc, QueuedRender entry, int frame)
        => Navigate(doc, Sought(doc, entry, frame));

    internal static IO<Unit> Navigate(RhinoDoc doc, IO<Unit> move, bool background = true)
        => IO.lift(() => {
            Atom<Option<Visit>> state = s_navigation.GetValue(doc, static _ => Atom(Option<Visit>.None));
            Option<Visit> prior = state.Value;
            Visit next = new();
            _ = state.Swap(_ => Some(next));
            prior.Iter(static visit => visit.Cancelled.Cancel());
            IO<Unit> run = from caller in IO.env
                           from linked in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller.Token, next.Cancelled.Token))
                           from scope in use(() => EnvIO.New(token: linked.Token, syncContext: caller.SyncContext))
                           from idle in Wait(prior)
                           from moved in (IO.lift(linked.Token.ThrowIfCancellationRequested) >> StopPlayback(doc) >> move).Scoped(Some(scope))
                           select unit;
            IO<Unit> finish = IO.lift(() => {
                _ = state.Swap(pending => pending.Filter(visit => !ReferenceEquals(visit, next)));
                next.Dispose();
                return ignore(next.Ended.TrySetResult());
            }).OnMainThread.Uninterrupted;
            return run.Ensuring(finish);
        }).Bind(run => background ? Start(doc, "Camera.Frame", run) : run).OnMainThread;

    private static IO<Unit> Wait(Option<Visit> visit)
        => visit.Map(held => Session.Waited(token => held.Ended.Task.WaitAsync(token).ToUnit())).IfNone(unitIO);

    internal static IO<Unit> Stop(RhinoDoc doc)
        => from pending in IO.lift(() => s_navigation.TryGetValue(doc, out Atom<Option<Visit>>? state)
               ? state.Value.Map(visit => { visit.Cancelled.Cancel(); return visit; }) : None).OnMainThread
           from idle in Wait(pending)
           from stopped in StopPlayback(doc)
           select unit;

    private static IO<Unit> StopPlayback(RhinoDoc doc)
        => from state in DarkroomState.ViewOf(doc).Read
           from stopped in state.Head.Bind(static view => view.CameraPlayback).Traverse(flight =>
               unitIO.Bind(_ => unless(flight.Ended.Task.IsCompleted, IO.lift(flight.Scope.Source.Cancel)).As()).OnMainThread
               .Bind(_ => unless(flight.Ended.Task.IsCompleted, Session.Waited(token => flight.Ended.Task.WaitAsync(token).ToUnit())).As())).As()
           select unit;

    private static string LoopName(CameraLoop loop) => Word(loop switch {
        CameraLoop.Once => "Camera.PlayOnce",
        CameraLoop.Repeat => "Camera.PlayRepeat",
        CameraLoop.PingPong => "Camera.PlayPingPong",
    });

    private static IO<Unit> Paused(RhinoDoc doc, QueuedRender entry, CameraPlayback lease)
        => from ended in StopPlayback(doc)
           from frame in lease.Presented.ValueIO
           from shown in when(frame >= 0, Seek(doc, entry, frame)).As()
           select unit;

    private static IO<Unit> Play(DarkroomState room, QueuedRender entry, Queue.Series series)
        => Navigate(room.Document, Playing(room, entry, series).OnMainThread);

    private static IO<Unit> Playing(DarkroomState room, QueuedRender entry, Queue.Series series) {
        RhinoDoc doc = room.Document;
        StateSource<DarkroomView> view = DarkroomState.ViewOf(doc);
        return (from caller in IO.env
                from scope in use(() => EnvIO.New(token: caller.Token, syncContext: caller.SyncContext))
                from allowed in IO.lift(Fault.Unless(room.CanRender, RhinoReason.Declined, entry.Id))
                from camera in entry.Camera(doc)
                from track in entry.Track(doc, series, camera)
                let output = track.Map(entry.OutputCamera)
                let lease = new CameraPlayback(entry.Id, scope, output)
                let start = room.View.CameraFrame.Filter(frame => frame.Entry == entry.Id && frame.Frame < output.Count - 1)
                    .Map(static held => held.Frame).IfNone(0)
                from acquired in Scopes.Acquired(view.Write(new Commit<DarkroomView>("", state =>
                    Fault.Unless(state.CameraPlayback.IsNone && state.Entry == Some(lease.Entry), RhinoReason.Taken, lease.Entry)
                        .Map(_ => state with { CameraPlayback = Some(lease), ShowViewport = true }))).Map(_ => lease),
                    held => DarkroomState.Write(doc, state => state.CameraPlayback == Some(held) ? state with { CameraPlayback = None } : state)
                        .Ensuring(IO.lift(() => ignore(held.Ended.TrySetResult()))))
                from ended in CameraPlayer.Preview(doc, new ViewportTarget.Active(), output,
                        new CameraPlaybackOptions(series.Rate) { Clock = DarkroomPlugIn.Clock, StartFrame = start, Loop = room.View.CameraLoop },
                        index => acquired.Presented.SwapIO(_ => index).Map(unit)).Scoped(Some(scope))
                    | @catch(static error => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(), static _ => unitIO)
                select unit).Bracket();
    }
}
