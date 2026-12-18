using System.ComponentModel.DataAnnotations;
using Darkroom.Queue;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Darkroom.Interface;

internal sealed record CameraPlayback(Guid Entry, EnvIO Scope) {
    internal TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
}

internal static class CameraRows {
    private enum MotionKind { Orbit, Keyframes, Flythrough, CameraAndTarget }
    private enum RailKind { Pick, Draw, Point }
    private enum PointChange { Move, Insert, Remove }

    private sealed record KeyPair(Guid Start, Guid End);

    internal static View Section(DarkroomState room, QueuedRender entry) {
        RhinoDoc doc = room.Document;
        Option<Series> motion = entry.Series.Filter(static series => series.Moves);
        bool playing = room.View.CameraPlayback.Exists(play => play.Entry == entry.Id);
        (Option<Guid> Id, RenderView View) current = (entry.SourceId, entry.View);
        Seq<View> edits = [
            ViewRows.Setting(Word("Camera.Source"), current, room.Queue.Sources, source =>
                room.Queue.Sources.Contains(source) ? Source(source.View)
                : DarkroomWords.Write(LocalText.Culture, "Camera.SourceMissing", ("name", Source(source.View))),
                source => Linked(doc, entry, source.View, source.Id)),
            new View.Flex(PhysicalAxis.Horizontal,
                Button("Camera.Freeze", Saved(room, entry)),
                Button("Camera.EditLens", Lensed(room, entry))) { Gap = Gap.Inner },
            .. entry.Framing.Map(_ => Button("Camera.ResetLens", Edited(doc, entry.Id, "Camera.ResetLens",
                static held => held with { Framing = None }))).ToSeq(),
            Button(entry.Series.IsSome ? "Camera.ChangeMotion" : "Camera.AddMotion", Motion(room, Some(entry))),
            .. motion.Map(series => new View.Flex(PhysicalAxis.Vertical,
                .. MotionRows(room, entry, series),
                Frame(room, entry, series, playing),
                Button(playing ? "Camera.Stop" : "Camera.Play", playing ? Stop(doc) : Play(room, entry, series)),
                new View.Flex(PhysicalAxis.Horizontal,
                    Button("Camera.Timing", Timed(room, entry, series)),
                    Button("Camera.RemoveMotion", Edited(doc, entry.Id, "Camera.RemoveMotion", static held => held with { Series = None }))) { Gap = Gap.Inner })
                { Gap = Gap.Inner }).ToSeq(),
        ];
        return ViewRows.Section(Word("Camera.Title"), edits,
            motion.Map<View>(series => new View.Text(DarkroomWords.Write(LocalText.Culture, "Camera.Length",
                ("duration", DarkroomWords.FormatSpan(series.Duration, LocalText.Culture)), ("rate", series.Rate))) { Role = TypeRole.Note }));
    }

    internal static string Source(RenderView source)
        => source switch {
            RenderView.Active => Word("Camera.Active"),
            RenderView.Specific { Viewport: var name } => DarkroomWords.Write(LocalText.Culture, "Camera.Viewport", ("name", name)),
            RenderView.Named { View: var name } => DarkroomWords.Write(LocalText.Culture, "Camera.Named", ("name", name)),
            RenderView.Snapshot { State: var name } => DarkroomWords.Write(LocalText.Culture, "Camera.Snapshot", ("name", name)),
        };

    internal static string Projection(CameraView camera)
        => Word(camera.Pose.Lens switch {
            CameraLens.Parallel => "Camera.Parallel",
            CameraLens.Perspective => "Camera.Perspective",
            CameraLens.TwoPoint => "Camera.TwoPoint",
        });

    internal static Widget Frustum(CameraView camera)
        => camera.Frustum(new Interval(0d, camera.TargetDepth)).Map(frustum =>
            new Widget(new WidgetPart(frustum.Edges.Map<Primitive>(line => new Primitive.Path((ScalarPoint)line.From, (ScalarPoint)line.To))) {
                Role = WidgetRole.Guide,
            })).IfFail(Widget.Empty);

    private static View Button(string key, IO<Unit> run) => ViewRows.Button(Word(key), Some(run));

    private static string Word(string key) => DarkroomWords.Write(LocalText.Culture, key);

    private static IO<Unit> Edited(RhinoDoc doc, Guid id, string message, Func<QueuedRender, QueuedRender> update)
        => Stop(doc) >> RenderQueue.Of(doc).Write(new Commit<RenderQueue>(Word(message), queue =>
            queue.Entries.Find(entry => entry.Id == id).ToFin(Fault.Of(DarkroomReason.Missing, id)).Map(entry => queue.Replaced(update(entry)))))
            >> ClearedFrame(doc, id);

    private static IO<Unit> ClearedFrame(RhinoDoc doc, Guid id)
        => DarkroomState.Write(doc, view => view.CameraFrame.Exists(frame => frame.Entry == id)
            ? view with { CameraFrame = None } : view);

    private static IO<Unit> Linked(RhinoDoc doc, QueuedRender entry, RenderView source, Option<Guid> id)
        => from exists in source.Exists(doc).OnMainThread
           from available in IO.lift(Fault.Unless(exists, DarkroomReason.Missing, Source(source)))
           from known in QueuedRender.Identify(doc, source)
           from matching in IO.lift(Fault.Unless(id == known, DarkroomReason.Missing, Source(source)))
           from linked in Edited(doc, entry.Id, "Camera.Link", held => held with { View = source, SourceId = id })
           select unit;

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
                   Framing = None,
               })
               select linked, echo: true)
           select unit;

    private static IO<Unit> Lensed(DarkroomState room, QueuedRender entry)
        => from stopped in Stop(room.Document)
           let frame = room.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(static held => held.Frame).IfNone(0)
           from camera in entry.Camera(room.Document, int.Clamp(frame, 0, int.Max(0, entry.Frames - 1)))
           from focal in camera.HorizontalFieldOfView.Match(
               Some: angle => Asked(room.Document, "Camera.FieldOfView", angle, Scale.Angle.Within(double.BitIncrement(0d), double.BitDecrement(Math.PI)),
                   radians => Lens(room.Document, entry, camera, new CameraFraming.FieldOfView(radians))),
               None: () => Asked(room.Document, "Camera.Width", camera.HorizontalWidth,
                   new Scale(new Notation.Number { Suffix = $" {camera.Unit.DisplaySymbol}" }).Above(double.BitIncrement(0d)),
                   width => Lens(room.Document, entry, camera, new CameraFraming.Width(width, camera.Unit))))
           select unit;

    private static IO<Unit> Lens(RhinoDoc doc, QueuedRender entry, CameraView camera, CameraFraming framing)
        => IO.lift(framing.Apply(camera)).Bind(_ => Edited(doc, entry.Id, "Camera.EditLens", held => held with { Framing = Some(framing) }));

    private static IO<Unit> Asked<T>(RhinoDoc doc, string message, T value, Scale scale, Func<T, IO<Unit>> save) where T : notnull
        => DarkroomPanel.Asked(doc, new Question<T>(Word(message), value, new Group<T>(
            new Field<T, T>(new Property<T, T>(new Key.Named(message), Word(message), Some) {
                Write = Some<Func<T, T, Fin<T>>>(static (_, changed) => changed),
                Domain = _ => new Domain<T>.Measured(scale),
            }))) {
            Accept = Some(Word("Views.Apply")),
        }, save);

    internal static IO<Unit> Motion(DarkroomState room, Option<QueuedRender> existing)
        => Start(room.Document, "Camera.AddMotion",
            from method in Choice(room.Document, "Camera.AddMotion", MotionKind.Orbit,
                [MotionKind.Orbit, MotionKind.Keyframes, MotionKind.Flythrough, MotionKind.CameraAndTarget], static method => new Item<MotionKind>(MotionName(method)))
            from stopped in Stop(room.Document)
            let entry = existing.IfNone(() => QueuedRender.Of(new RenderView.Active()))
            from camera in entry.Camera(room.Document)
            from authored in method switch {
                MotionKind.Orbit => IO.lift(() => {
                    CameraPose model = camera.In(room.Document.ModelUnits).Pose;
                    return Fault.Unless(Vector3d.CrossProduct(model.Frame.Origin - model.Target, Vector3d.ZAxis).Length > room.Document.ModelAbsoluteTolerance,
                            RhinoReason.Invalid, Word("Camera.OrbitAxis"))
                        .Bind(_ => AnimationKind.Turntable.Orbit(model, int.CreateChecked(double.Ceiling(Math.Tau / RhinoMath.DefaultAngleTolerance))))
                        .Map<AnimationKind>(static orbit => orbit);
                }).OnMainThread,
                MotionKind.Keyframes => Connect(room.Document, entry.SourceId).Map<AnimationKind>(static keys => keys),
                MotionKind.Flythrough => Rail(room.Document, false).Map<AnimationKind>(static path => new AnimationKind.Flythrough(path)),
                MotionKind.CameraAndTarget =>
                    from eye in Rail(room.Document, false)
                    from aim in Rail(room.Document, true)
                    select (AnimationKind)new AnimationKind.CameraAndTarget(eye, aim),
            }
            from nativeFrames in use(Calls.Of(() => room.Document.AnimationProperties))
                .Map(static held => held.FrameCount).Bracket().OnMainThread
            let inherited = entry.Series
            let minimum = authored is AnimationKind.Keyframes keys ? keys.Views.Count : 2
            let sequence = new AnimationSequence(authored, int.Max(minimum, inherited.Map(static series => series.Count)
                .IfNone(nativeFrames > 1 ? nativeFrames : 96)), "", None, None, AnimationQuality.Rendered)
            let series = inherited.Map(value => value with { Sequence = sequence }).IfNone(() => new Series(sequence))
            from saved in existing.IsSome ? ChangedMotion(room, entry, camera, series)
                : Validated(room.Document, entry, camera, series).Bind(_ => ViewRows.SavedCamera(room,
                    new ViewportTarget.Active(), Some(camera), Some(series)))
            select saved);

    private static string MotionName(MotionKind kind)
        => Word(kind switch {
            MotionKind.Orbit => "AddView.Turntable",
            MotionKind.Keyframes => "Camera.Connect",
            MotionKind.Flythrough => "AddView.FlyThrough",
            MotionKind.CameraAndTarget => "Camera.AimAlongPath",
        });

    private static IO<Unit> Start(RhinoDoc doc, string message, IO<Unit> work)
        => IO.lift(() => ignore(Session.StartAsync(
            (work | @catch(static error => error.IsCancellation || error.Is(Errors.Cancelled), static _ => unitIO)
                  | @catch(static error => error.IsExpected, error => new Notice.Toast(doc,
                      new ViewportSet.One(new ViewportTarget.Active()), error.Message).Show().Map(unit))).Bracket(), Word(message))));

    private static IO<T> Answer<T>(RhinoDoc doc, Question<T> question) where T : notnull
        => DarkroomPanel.Interface.Show(doc).Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(answer => answer.Match(Some: IO.pure, None: () => IO.fail<T>(Errors.Cancelled)));

    private static IO<T> Choice<T>(RhinoDoc doc, string key, T initial, Seq<T> options, Func<T, Item<T>> face) where T : notnull
        => Answer(doc, new Question<T>(Word(key), initial,
            new Group<T>(ChoiceField<T, T>(key, static value => value, static (_, value) => value, options, face))) {
            Accept = Some(Word("Views.Apply")),
        });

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
                   polyline => Viewports.With(doc, new ViewportTarget.Active(), row => IO.lift(() =>
                       Fault.Unless(Viewports.SpaceIn(row.Viewport) == Space.Model && polyline.IsValid, RhinoReason.Invalid, Word("Camera.ModelPath"))
                           .Map<AnimationPath>(_ => new AnimationPath.FromPoints(toSeq(polyline)))))).Ask(doc),
               RailKind.Pick => Prompt.Of(Word(target ? "Camera.ChooseAimRail" : "Camera.ChooseRail"), new ObjectRequest(ObjectType.Curve) {
                   PreSelect = false,
                   DeselectAllBeforePostSelect = false,
                   UnselectObjectsOnExit = true,
                   Filter = Some<GetObjectGeometryFilter>(static (owner, geometry, _) => owner.Attributes.Space == ActiveSpace.ModelSpace && geometry is Curve),
               },
                   static picks => IO.lift(picks.Head.ToFin(Fault.Of(RhinoReason.Missing, ObjectType.Curve))
                       .Map<AnimationPath>(static pick => new AnimationPath.FromCurve(pick.ObjectId)))).Ask(doc),
               RailKind.Point => Prompt.Of(Word("AddView.CameraTarget"), new PointRequest { Guide = new() { Elevator = ElevatorMode.FromPlane } },
                   pick => ModelPoint(doc, pick).Map<AnimationPath>(static point => new AnimationPath.FromPoints([point]))).Ask(doc),
           })
           select chosen;

    private static IO<Point3d> ModelPoint(RhinoDoc doc, PointPick pick)
        => Viewports.With(doc, pick.View.Map(static view => view.Viewport).IfNone(static () => new ViewportTarget.Active()), row =>
            IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport) == Space.Model && pick.Point.IsValid, RhinoReason.Invalid, pick.Point)
                .Map(_ => pick.Point)));

    private static IO<T> Picking<T>(RhinoDoc doc, IO<T> pick)
        => DarkroomState.PickingCamera(doc, MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> pick);

    private static Seq<View> MotionRows(DarkroomState room, QueuedRender entry, Series series)
        => series.Sequence.Kind switch {
            AnimationKind.Keyframes keys => KeyRows(room, entry, keys),
            AnimationKind.Flythrough flight => [
                PathRow(room, entry, flight.Path, false, path => flight with { Path = path }),
                new View.Flex(PhysicalAxis.Horizontal,
                    Button("Camera.LookAhead", Asked(room.Document, "Camera.LookAhead", flight.LookAhead.IfNone(1d / series.Count),
                        Scale.Percent.Within(0.01d, 0.99d), share => ChangedKind(room, entry, flight with { LookAhead = Some(share) }))),
                    .. flight.LookAhead.Map(_ => Button("Camera.ResetLookAhead",
                        Start(room.Document, "Camera.ResetLookAhead", ChangedKind(room, entry, flight with { LookAhead = None })))).ToSeq()) { Gap = Gap.Inner },
            ],
            AnimationKind.CameraAndTarget rails => [
                PathRow(room, entry, rails.Camera, false, path => rails with { Camera = path }),
                PathRow(room, entry, rails.Target, true, path => rails with { Target = path }),
            ],
            AnimationKind.Turntable => [new View.Text(Word("AddView.Turntable")) { Role = TypeRole.Note }],
            AnimationKind.Sun => [],
        };

    private static Seq<View> KeyRows(DarkroomState room, QueuedRender entry, AnimationKind.Keyframes keys) {
        Seq<(Guid Id, string Name)> names = Named(room);
        Seq<Guid> choices = names.Map(static row => row.Id).Strict();
        Seq<(Guid View, CameraPacing Departure)> stops = keys.Views.Map((id, index) =>
            (id, index < keys.Departures.Count ? keys.Departures[index] : CameraPacing.Linear)).Strict();
        IO<Unit> Changed(Seq<(Guid View, CameraPacing Departure)> next) => ChangedKind(room, entry, keys with {
            Views = next.Map(static cue => cue.View).Strict(),
            Departures = next.Map(static cue => cue.Departure).Strict(),
        });
        IO<Guid> Choose(Guid current, string key) => Choice(room.Document, key, current, choices, id => NamedItem(names, id));
        IO<Unit> Move(int from, int to) => Start(room.Document, "Camera.Reorder", Changed(At(At(stops, from, stops[to]), to, stops[from])));
        return [
            .. stops.Map((cue, index) => new View.Flex(PhysicalAxis.Vertical,
                ViewRows.Line(NamedItem(names, cue.View).Name,
                    new View.Flex(PhysicalAxis.Horizontal,
                        ViewRows.Button(Word("Camera.ReplaceView"), Conversions.Present(!choices.IsEmpty,
                            Start(room.Document, "Camera.ReplaceView", Choose(choices.Contains(cue.View) ? cue.View : choices.Head.IfNone(cue.View), "Camera.ReplaceView")
                                .Bind(next => Changed(At(stops, index, (next, cue.Departure))))))),
                        ViewRows.Button(Word("Camera.MoveEarlier"), index > 0 ? Some(Move(index, index - 1)) : None),
                        ViewRows.Button(Word("Camera.MoveLater"), index < stops.Count - 1 ? Some(Move(index, index + 1)) : None),
                        ViewRows.Button(Word("Camera.RemovePoint"), stops.Count > 2
                            ? Some(Start(room.Document, "Camera.RemovePoint", Changed(stops.Take(index) + stops.Skip(index + 1))))
                            : None)) { Gap = Gap.Inner }),
                .. index < stops.Count - 1
                    ? Seq(ViewRows.Setting(Word("Camera.Departure"), cue.Departure, toSeq(Enum.GetValues<CameraPacing>()), Pace,
                        pace => Start(room.Document, "Camera.Departure", Changed(At(stops, index, (cue.View, pace))))))
                    : []) { Gap = Gap.Inner }),
            ViewRows.Button(Word("Camera.AddView"), choices.Head.Map(id => Start(room.Document, "Camera.AddView",
                Choose(id, "Camera.AddView").Bind(next => Changed(stops.Add((next, CameraPacing.Linear))))))),
        ];
    }

    private static string Pace(CameraPacing pacing) => Word(pacing switch {
        CameraPacing.Linear => "Camera.PaceLinear",
        CameraPacing.EaseIn => "Camera.PaceIn",
        CameraPacing.EaseOut => "Camera.PaceOut",
        CameraPacing.EaseInOut => "Camera.PaceInOut",
        CameraPacing.Hold => "Camera.PaceHold",
        _ => "Camera.PaceLinear",
    });

    private static View PathRow(DarkroomState room, QueuedRender entry, AnimationPath path, bool target, Func<AnimationPath, AnimationKind> kind) {
        string title = target ? "Camera.TargetPath" : "Camera.EyePath";
        IO<Unit> Changed(AnimationPath next) => ChangedKind(room, entry, kind(next));
        return ViewRows.Section(Word(title), [
            new View.Text(path switch {
                AnimationPath.FromPoints { Points.Count: 1 } => Word("Camera.FixedPoint"),
                AnimationPath.FromPoints points => DarkroomWords.Write(LocalText.Culture, "Camera.PointCount", ("count", points.Points.Count)),
                AnimationPath.FromCurve => Word("Camera.LinkedCurve"),
            }) { Role = TypeRole.Note },
            new View.Flex(PhysicalAxis.Horizontal, [
                Button("Camera.ReplacePath", Start(room.Document, title, Rail(room.Document, target).Bind(Changed))),
                .. path is AnimationPath.FromPoints { Points.Count: 1 } ? [] : Seq(
                    Button("Camera.ReversePath", Start(room.Document, title, Changed(path switch {
                        AnimationPath.FromPoints points => points with { Points = points.Points.Rev().Strict() },
                        AnimationPath.FromCurve curve => curve with { Reversed = !curve.Reversed },
                    })))),
                .. path is AnimationPath.FromPoints drawn ? Seq(Button("Camera.EditPoints",
                    Start(room.Document, title, EditPoints(room.Document, drawn).Bind(Changed)))) : [],
            ]) { Gap = Gap.Inner },
        ], None);
    }

    private static IO<AnimationPath> EditPoints(RhinoDoc doc, AnimationPath.FromPoints path)
        => from edit in Choice(doc, "Camera.EditPoints", PointChange.Move, path.Points.Count switch {
               1 => [PointChange.Move],
               2 => [PointChange.Move, PointChange.Insert],
               _ => [PointChange.Move, PointChange.Insert, PointChange.Remove],
           },
               static action => new Item<PointChange>(Word(action switch {
                   PointChange.Move => "Camera.MovePoint",
                   PointChange.Insert => "Camera.InsertPoint",
                   PointChange.Remove => "Camera.RemovePoint",
               })))
           let points = path.Points
           let indices = toSeq(Enumerable.Range(0, points.Count - (edit == PointChange.Insert ? 1 : 0)))
           let label = edit == PointChange.Insert ? "Camera.Segment" : "Camera.Point"
           from index in Choice(doc, "Camera.EditPoints", 0, indices,
               index => new Item<int>(DarkroomWords.Write(LocalText.Culture, label, ("index", index + 1))) {
                   Note = Some(points[index].ToString()),
               })
           let others = edit == PointChange.Insert ? points.Take(index + 1).Add(points[index]) + points.Skip(index + 1) : points
           let slot = edit == PointChange.Insert ? index + 1 : index
           from next in edit == PointChange.Remove ? IO.pure(points.Take(index) + points.Skip(index + 1))
               : Picking(doc, Prompt.Of(Word("Camera.PlacePoint"), new PointRequest {
                       Base = Some(points[index]),
                       Guide = new() { Elevator = ElevatorMode.FromPlane },
                       Preview = Some<Func<PointMove, Widget>>(move => RailGuide(At(others, slot, move.At), slot)),
                   }, pick => ModelPoint(doc, pick).Map(at => At(others, slot, at))).Ask(doc))
           select (AnimationPath)(path with { Points = next });

    private static Seq<T> At<T>(Seq<T> values, int index, T value)
        => values.Take(index).Add(value) + values.Skip(index + 1);

    private static Widget RailGuide(Seq<Point3d> points, int active)
        => new([
            .. points.Count > 1
                ? Seq(new WidgetPart(new Primitive.Path(points.Map(static point => (ScalarPoint)point))) { Role = WidgetRole.Guide }) : [],
            new WidgetPart(new Primitive.Grip(points[active])) { Role = WidgetRole.Caught },
        ]);

    private static IO<Unit> ChangedKind(DarkroomState room, QueuedRender entry, AnimationKind kind)
        => from stopped in Stop(room.Document)
           from series in IO.lift(entry.Series.ToFin(Fault.Of(DarkroomReason.NoAnimation, entry.Label)))
           let minimum = kind is AnimationKind.Keyframes keys ? keys.Views.Count : 2
           from camera in entry.Camera(room.Document)
           from saved in ChangedMotion(room, entry, camera, series with { Sequence = series.Sequence with {
               Kind = kind, Frames = int.Max(minimum, series.Count),
           } })
           select saved;

    private static IO<Unit> Validated(RhinoDoc doc, QueuedRender entry, CameraView camera, Series series)
        => from track in entry.Track(doc, series, camera)
           let checks = int.Min(track.Count, int.CreateChecked(double.Ceiling(Math.Tau / RhinoMath.DefaultAngleTolerance)))
           from valid in IO.lift(toSeq(Enumerable.Range(0, checks)).Traverse(index =>
               track.Frame((int)((long)index * (track.Count - 1) / int.Max(1, checks - 1))).Map(static _ => unit)).As())
           select unit;

    private static IO<Unit> ChangedMotion(DarkroomState room, QueuedRender entry, CameraView opening, Series series)
        => from valid in Validated(room.Document, entry, opening, series)
           from stopped in Stop(room.Document)
           from saved in RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(Word("Camera.ChangeMotion"), queue =>
               queue.Entries.Find(held => held.Id == entry.Id && held.Series == entry.Series)
                   .ToFin(Fault.Of(RhinoReason.Mismatched, entry.Label))
                   .Map(held => queue.Replaced(held with { Series = Some(series) }))))
           from reset in ClearedFrame(room.Document, entry.Id)
           select unit;

    private sealed record Timing([property: Range(2, int.MaxValue)] int Frames, [property: Range(1d, 240d)] double Rate);

    internal static IO<Unit> Timed(DarkroomState room, QueuedRender entry, Series series)
        => Start(room.Document, "Camera.Timing",
            from timing in Answer(room.Document, new Question<Timing>(Word("Camera.Timing"), new Timing(series.Count, series.Rate), Group.Derived<Timing>()) {
                Accept = Some(Word("Views.Apply")),
            })
            from stopped in Stop(room.Document)
            from camera in entry.Camera(room.Document)
            from changed in ChangedMotion(room, entry, camera, series with {
                Rate = timing.Rate, Sequence = series.Sequence with { Frames = timing.Frames },
            })
            select changed);

    private static View Frame(DarkroomState room, QueuedRender entry, Series series, bool playing) {
        int at = room.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(held => int.Min(held.Frame + 1, series.Count)).IfNone(1);
        string caption = DarkroomWords.Write(LocalText.Culture, "Camera.FrameOf", ("frame", at), ("frames", series.Count));
        Bound<int> bound = new(new Key.Path([DarkroomInterface.KeyOf(entry.Id), new Key.Named("Camera.Frame")]), Word("Camera.Frame"), Some(at), edit =>
            when(!playing && edit.Phase == EditPhase.Commit, Start(room.Document, "Camera.Frame",
                IO.lift(edit.Change(at)).Bind(frame => Sought(room.Document, entry, frame - 1)))).As()) {
            Domain = new Domain<int>.Measured(Scale.Count.Within(1d, series.Count)), Settable = !playing && series.Count > 1,
        };
        return ViewRows.Line(caption, new Bar<int>(bound) { Filled = false, Ends = true }.Stretched(PhysicalAxis.Horizontal));
    }

    private static IO<Unit> Sought(RhinoDoc doc, QueuedRender entry, int frame)
        => from stopped in Stop(doc)
           from camera in entry.Camera(doc, frame)
           from shown in CameraPlayer.Show(doc, new ViewportTarget.Active(), camera)
           from selected in DarkroomState.Write(doc, view => view with { CameraFrame = Some((entry.Id, frame)), ShowViewport = true })
           select unit;

    internal static IO<Unit> Stop(RhinoDoc doc)
        => from state in DarkroomState.ViewOf(doc).Read
           from stopped in state.Head.Bind(static view => view.CameraPlayback).Traverse(flight =>
               unitIO.Bind(_ => unless(flight.Ended.Task.IsCompleted, IO.lift(flight.Scope.Source.Cancel)).As()).OnMainThread
               .Bind(_ => unless(flight.Ended.Task.IsCompleted, Session.Waited(token => flight.Ended.Task.WaitAsync(token).ToUnit())).As())).As()
           select unit;

    private static IO<Unit> Play(DarkroomState room, QueuedRender entry, Series series)
        => Start(room.Document, "Camera.Play", Playing(room, entry, series).OnMainThread);

    private static IO<Unit> Playing(DarkroomState room, QueuedRender entry, Series series) {
        RhinoDoc doc = room.Document;
        StateSource<DarkroomView> view = DarkroomState.ViewOf(doc);
        return (from caller in IO.env
                from scope in use(() => EnvIO.New(token: caller.Token, syncContext: caller.SyncContext))
                let lease = new CameraPlayback(entry.Id, scope)
                from allowed in IO.lift(Fault.Unless(room.CanRender, RhinoReason.Declined, entry.Id))
                from camera in entry.Camera(doc)
                from track in entry.Track(doc, series, camera)
                let output = track.Map(entry.OutputCamera)
                let start = room.View.CameraFrame.Filter(frame => frame.Entry == entry.Id && frame.Frame < output.Count - 1)
                    .Map(static held => held.Frame).IfNone(0)
                from acquired in view.Write(new Commit<DarkroomView>("", state =>
                    Fault.Unless(state.CameraPlayback.IsNone && state.Entry == Some(lease.Entry), RhinoReason.Taken, lease.Entry)
                        .Map(_ => state with { CameraPlayback = Some(lease), ShowViewport = true })))
                let release = DarkroomState.Write(doc, state => state.CameraPlayback == Some(lease) ? state with { CameraPlayback = None } : state)
                    .Ensuring(IO.lift(() => ignore(lease.Ended.TrySetResult())))
                from ended in (CameraPlayer.Preview(doc, new ViewportTarget.Active(), output,
                            new CameraPlaybackOptions(series.Rate) { Clock = DarkroomPlugIn.Clock, StartFrame = start }).Scoped(Some(scope))
                        | @catch(static error => error.IsCancellation || error.Is(Errors.Cancelled), static _ => unitIO))
                    .Ensuring(release)
                select unit).Bracket();
    }
}
