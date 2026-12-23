using Darkroom.Interface.Views;
using System.ComponentModel.DataAnnotations;
using Darkroom.Queue.Planning;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino;

namespace Darkroom.Interface.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraMotion {
    private sealed record Timing([property: Range(2, int.MaxValue)] int Frames, [property: Range(1d, 240d)] double Rate);

    private static readonly Seq<bool> s_rails = [false, true];
    private static readonly Notation.Time s_cueTime = new(NodaTime.Duration.FromMilliseconds(1));

    private static QuantityFormat CueFormat => new(LocalText.Culture);

    // --- [CREATION]

    internal static IO<Unit> Add(DarkroomState room, Option<QueuedRender> existing)
        => CameraNavigation.Start(room.Document, "Camera.AddMotion",
            from method in Offered<(QueuedRender Entry, CameraView Camera), AnimationKind>(room.Document, "Camera.AddMotion", [
                ("AddView.Turntable", input => IO.lift<AnimationKind>(() =>
                    new AnimationKind.Orbit(input.Camera.In(room.Document.ModelUnits).Pose.Target, Vector3d.ZAxis, double.Tau)).OnMainThread),
                ("Camera.Connect", input => Connect(room.Document, input.Entry.SourceId).Map<AnimationKind>(static keys => keys)),
                ("AddView.FlyThrough", _ => Rail(room.Document, target: false).Map<AnimationKind>(static path => new AnimationKind.Flythrough(path))),
                ("Camera.AimAlongPath", _ => from eye in Rail(room.Document, target: false)
                    from aim in Rail(room.Document, target: true)
                    select (AnimationKind)new AnimationKind.CameraAndTarget(eye, aim)),
            ])
            from stopped in CameraNavigation.Stop(room.Document)
            let entry = existing.IfNone(() => QueuedRender.Of(new RenderView.Active()))
            from camera in entry.Camera(room.Document)
            from authored in method((entry, camera))
            from nativeFrames in use(Calls.Of(() => room.Document.AnimationProperties))
                .Map(static held => held.FrameCount).Bracket().OnMainThread
            let inherited = entry.Series
            let sequence = new AnimationSequence(authored, int.Max(MinimumFrames(authored), inherited.Map(static series => series.Count)
                .IfNone(nativeFrames > 1 ? nativeFrames : 96)), "", None, None, AnimationQuality.Rendered)
            let series = inherited.Map(value => value with { Sequence = sequence }).IfNone(() => new AnimationSeries(sequence))
            from saved in existing.IsSome ? Changed(room, entry, series, Some(camera))
                : Validated(room.Document, entry, camera, series).Bind(_ => ViewRows.SavedCamera(room,
                    new ViewportTarget.Active(), Some(camera), Some(series)))
            select saved);

    private static IO<T> Answer<T>(RhinoDoc doc, Question<T> question) where T : notnull
        => DarkroomPanel.Interface.Show(doc).Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(answer => answer.Match(Some: IO.pure, None: () => IO.fail<T>(Errors.Cancelled)));

    private static IO<T> Choice<T>(RhinoDoc doc, string key, T initial, Seq<T> options, Func<T, Item<T>> face) where T : notnull
        => Answer(doc, PanelLayout.Choices(key, initial, options, face));

    private static Seq<(Guid Id, string Name)> Named(DarkroomState room)
        => room.Queue.Sources.Choose(static source => source.View is RenderView.Named { View: var name }
            ? source.Id.Map(id => (Id: id, Name: name)) : None).Strict();

    private static IO<AnimationKind.Keyframes> Connect(RhinoDoc doc, Option<Guid> source)
        => from rows in NamedViews.Table.Entries(doc).OnMainThread
           let names = rows.Choose(static row => row.Id.Map(id => (Id: id, row.Name))).Strict()
           from enough in IO.lift(Fault.Unless(!names.IsEmpty, RhinoReason.Missing, DarkroomWords.Write(LocalText.Culture, "Camera.NeedNamedView")))
           let first = source.Filter(id => names.Exists(name => name.Id == id)).IfNone(() => names[0].Id)
           let last = names.Find(row => row.Id != first).Map(static row => row.Id).IfNone(first)
           let ids = names.Map(static row => row.Id).Strict()
           from pair in Answer(doc, new Question<(Guid Start, Guid End)>(DarkroomWords.Write(LocalText.Culture, "Camera.Connect"), (first, last), new Group<(Guid Start, Guid End)>(
               PanelLayout.ChoiceField<(Guid Start, Guid End), Guid>("Camera.FirstView", static pair => pair.Start, static (pair, id) => (id, pair.End), ids, id => NamedItem(names, id)),
               PanelLayout.ChoiceField<(Guid Start, Guid End), Guid>("Camera.LastView", static pair => pair.End, static (pair, id) => (pair.Start, id), ids, id => NamedItem(names, id)))) {
               Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
           })
           select new AnimationKind.Keyframes([new CameraCue(pair.Start), new CameraCue(pair.End)]);

    private static Item<Guid> NamedItem(Seq<(Guid Id, string Name)> names, Guid id)
        => new(names.Find(row => row.Id == id).Map(static row => row.Name).IfNone(() => DarkroomWords.Write(LocalText.Culture, "Camera.KeyMissing")));

    private static IO<Func<T, IO<TResult>>> Offered<T, TResult>(RhinoDoc doc, string key, Seq<(string Caption, Func<T, IO<TResult>> Work)> choices)
        => Choice(doc, key, choices[0], choices, static option => new Item<(string Caption, Func<T, IO<TResult>> Work)>(DarkroomWords.Write(LocalText.Culture, option.Caption)))
            .Map(static option => option.Work);

    private static IO<AnimationPath> Rail(RhinoDoc doc, bool target)
        => Offered<Unit, AnimationPath>(doc, target ? "Camera.TargetPath" : "Camera.EyePath", [
               ("Camera.DrawPath", _ => Prompt.Of(DarkroomWords.Write(LocalText.Culture, target ? "Camera.DrawAimRail" : "Camera.DrawEyeRail"),
                   new PolylineRequest { MinimumPoints = Some(2) }, polyline => Viewports.With(doc, new ViewportTarget.Active(), row => IO.lift<AnimationPath>(() =>
                       Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && polyline.IsValid, RhinoReason.Invalid, DarkroomWords.Write(LocalText.Culture, "Camera.ModelPath"))
                           .Map<AnimationPath>(_ => new AnimationPath.FromPoints(toSeq(polyline.IsClosed ? polyline.Take(polyline.Count - 1) : polyline)) { Smooth = true, Closed = polyline.IsClosed })))).Ask(doc)),
               ("Camera.LinkCurve", _ => Prompt.Of(DarkroomWords.Write(LocalText.Culture, target ? "Camera.ChooseAimRail" : "Camera.ChooseRail"),
                   new ObjectRequest(ObjectType.Curve) {
                       PreSelect = true, DeselectAllBeforePostSelect = false,
                       Filter = Some<GetObjectGeometryFilter>(static (owner, geometry, _) => owner is CurveObject
                           && owner.Attributes.Space is ActiveSpace.ModelSpace && geometry is Curve),
                   }, static picks => IO.lift(Fault.Unless(picks.Count is 1, RhinoReason.Mismatched, (ObjectType.Curve, picks.Count))
                       .Map<AnimationPath>(_ => new AnimationPath.FromCurve(picks[0].ObjectId)))).Ask(doc)),
               .. target ? Seq<(string Caption, Func<Unit, IO<AnimationPath>> Work)>(("Camera.AimPoint", _ => Prompt.Of(DarkroomWords.Write(LocalText.Culture, "AddView.CameraTarget"),
                   new PointRequest { Guide = new() { Elevator = ElevatorMode.FromPlane } },
                   pick => ModelPoint(doc, pick).Map<AnimationPath>(static point => new AnimationPath.FromPoints([point]))).Ask(doc))) : [],
           ]).Bind(operation => Picking(doc, operation(unit)));

    private static IO<Point3d> ModelPoint(RhinoDoc doc, PointPick pick)
        => Viewports.With(doc, pick.View.Map(static view => view.Viewport).IfNone(static () => new ViewportTarget.Active()), row =>
            IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && pick.Point.IsValid, RhinoReason.Invalid, pick.Point)
                .Map(_ => pick.Point)));

    internal static IO<T> Picking<T>(RhinoDoc doc, IO<T> pick)
        => DarkroomState.PickingCamera(doc, MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> pick);

    // --- [ROWS]

    internal static Seq<View> Rows(DarkroomState room, QueuedRender entry, AnimationSeries series)
        => series.Sequence.Kind switch {
            AnimationKind.Keyframes keys => [
                PanelLayout.Setting(DarkroomWords.Write(LocalText.Culture, "Camera.Interpolation"), keys.Interpolation, toSeq(Enum.GetValues<CameraInterpolation>()),
                    static kind => DarkroomWords.Write(LocalText.Culture, kind switch {
                        CameraInterpolation.Spline => "Camera.InterpolationSpline",
                        CameraInterpolation.RelativePose => "Camera.InterpolationPose",
                    }),
                    kind => CameraNavigation.Start(room.Document, "Camera.Interpolation", ChangedKind(room, entry, keys with { Interpolation = kind }))),
                .. KeyRows(room, entry, series, keys),
            ],
            AnimationKind.Flythrough flight => [
                .. CameraGuides.RailAt(flight, target: false).Map(rail => PathRow(room, entry, rail.Path, target: false, rail.Replace)).ToSeq(),
                new View.Flex(PhysicalAxis.Horizontal, [
                    CameraRows.Number(entry, "Camera.LookAhead", flight.LookAhead.IfNone(1d / series.Count),
                        Scale.Percent.Within(0.01d, 0.99d), share => ChangedKind(room, entry, flight with { LookAhead = Some(share), RecordedTargets = None })),
                    .. flight.LookAhead.Map(_ => CameraRows.Button("Camera.ResetLookAhead",
                        CameraNavigation.Start(room.Document, "Camera.ResetLookAhead", ChangedKind(room, entry, flight with { LookAhead = None })))).ToSeq(),
                ]) { Gap = Gap.Inner },
            ],
            AnimationKind.CameraAndTarget rails => s_rails.Choose(target => CameraGuides.RailAt(rails, target)
                .Map(rail => PathRow(room, entry, rail.Path, target, rail.Replace))),
            AnimationKind.Orbit orbit => OrbitRows(room, entry, orbit),
            AnimationKind.Turntable => [new View.Text(DarkroomWords.Write(LocalText.Culture, "AddView.Turntable")) { Role = TypeRole.Note }],
            AnimationKind.Sun => [],
        };

    private static Seq<View> OrbitRows(DarkroomState room, QueuedRender entry, AnimationKind.Orbit orbit) {
        RhinoDoc doc = room.Document;
        IO<Unit> Changed(AnimationKind.Orbit next) => ChangedKind(room, entry, next);
        return [
            new View.Flex(PhysicalAxis.Horizontal,
                CameraRows.Button("Camera.OrbitPivot", CameraNavigation.Start(doc, "Camera.OrbitPivot", Picking(doc, Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Camera.OrbitPivot"),
                    new PointRequest { Base = Some(orbit.Pivot), Guide = new() { Elevator = ElevatorMode.FromPlane } },
                    pick => ModelPoint(doc, pick)).Ask(doc)).Bind(point => Changed(orbit with { Pivot = point })))),
                CameraRows.Button("Camera.OrbitReverse", CameraNavigation.Start(doc, "Camera.OrbitReverse", Changed(orbit with { Sweep = -orbit.Sweep })))) { Gap = Gap.Inner },
            CameraRows.Number(entry, "Camera.OrbitSweep", orbit.Sweep, Scale.Angle.Within(-double.Tau, double.Tau), sweep => Changed(orbit with { Sweep = sweep })),
        ];
    }

    private static Seq<View> KeyRows(DarkroomState room, QueuedRender entry, AnimationSeries series, AnimationKind.Keyframes keys) {
        RhinoDoc doc = room.Document;
        Seq<(Guid Id, string Name)> names = Named(room);
        Seq<Guid> choices = names.Map(static row => row.Id).Strict();
        Lst<CameraCue> stops = toList(keys.Cues);
        Seq<Option<Easing>> paces = [Some(Easing.Linear), Some(Easing.EaseIn), Some(Easing.EaseOut), Some(Easing.EaseInOut), None];
        Option<Seq<int>> schedule = keys.Schedule(series.Count).ToOption().Map(static cues => cues.Map(static cue => cue.Frame));
        Seq<int> cuts = KeyPlanSnapshot.Held(room).Map(plan => plan.Cuts(entry.Id)).IfNone([]);
        IO<Unit> Changed(Lst<CameraCue> next) => ChangedKind(room, entry, keys with { Cues = toSeq(next) });
        IO<Unit> Insertion(int index, string key) => Choice(doc, key, choices[0], choices, id => NamedItem(names, id)).Bind(next => Changed(stops.Insert(index, new CameraCue(next))));
        return [
            .. toSeq(stops).Map(CueRow),
            PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Camera.AddView"), choices.Head.Map(_ => CameraNavigation.Start(doc, "Camera.AddView",
                Insertion(stops.Count, "Camera.AddView")))),
        ];

        static string Pace(Option<Easing> pacing) => DarkroomWords.Write(LocalText.Culture, pacing.Match(
            Some: ease => ease == Easing.EaseIn ? "Camera.PaceIn"
                : ease == Easing.EaseOut ? "Camera.PaceOut" : ease == Easing.EaseInOut ? "Camera.PaceInOut" : "Camera.PaceLinear",
            None: static () => "Camera.PaceHold"));

        View CueRow(CameraCue cue, int index) {
            int last = stops.Count - 1;
            string name = NamedItem(names, cue.View).Name;
            Key key = DarkroomInterface.KeyOf(cue.Occurrence).Under(new Key.Named(nameof(KeyRows)).Under(DarkroomInterface.KeyOf(entry.Id)));
            Option<int> frame = schedule.Bind(frames => frames.At(index));
            string caption = frame.Map(at => CueCaption(name, at, series.Rate, "Camera.CueAt")).IfNone(name);
            Option<(int First, int Last)> interval = schedule.Map(frames => (
                First: index > 0 ? frames[index - 1] + 1 : 0,
                Last: index < last ? frames[index + 1] - 1 : series.Count - 1)).Filter(bounds => bounds.First < bounds.Last);
            IO<Unit> Apply(CameraCue next) => Changed(stops.SetItem(index, next));
            IO<Unit> Move(int to) => Changed(stops.SetItem(index, stops[to] with { Station = cue.Station })
                .SetItem(to, cue with { Station = stops[to].Station }));

            IO<Unit> Removed() => Changed(stops.RemoveAt(index));
            return new View.Opening(new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 },
                new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, [
                    PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Views.Stand"), frame.Map(_ => CameraNavigation.Seek(doc, entry, cue.Occurrence)),
                        frame.Map(at => CueCaption(name, at, series.Rate, "Camera.VisitCue"))),
                    .. frame.Filter(at => cuts.Exists(cut => cut == at)).Map(at => CameraRows.Button("Camera.BeforeCut",
                        CameraNavigation.Seek(doc, entry, at - 1))).ToSeq(),
                    PanelLayout.Setting(DarkroomWords.Write(LocalText.Culture, "Camera.ReplaceView"), cue.View, choices, id => NamedItem(names, id).Name,
                        id => Apply(cue with { View = id })),
                    .. Conversions.Present(index < last, PanelLayout.Setting(DarkroomWords.Write(LocalText.Culture, "Camera.Departure"), cue.Departure,
                        paces, Pace, pace => Apply(cue with { Departure = pace }))).ToSeq(),
                    .. interval.Bind(bounds => frame.Map(at => CameraRows.Number(entry, "Camera.CueTime", at / series.Rate,
                        new Scale(s_cueTime).Within(bounds.First / series.Rate, bounds.Last / series.Rate),
                        seconds => {
                            int changed = int.Clamp(int.CreateChecked(double.Round(seconds * series.Rate, MidpointRounding.AwayFromZero)),
                                bounds.First, bounds.Last);
                            return Apply(cue with { Station = Some((double)changed / (series.Count - 1)) });
                        }, Some(key)))).ToSeq(),
                    .. cue.Station.Map(_ => CameraRows.Button("Camera.CueAutoTime", Apply(cue with { Station = None }))).ToSeq(),
                    new View.Flex(PhysicalAxis.Horizontal, [
                        .. index > 0 ? Seq(CameraRows.Button("Camera.MoveEarlier", Move(index - 1))) : [],
                        .. index < last ? Seq(CameraRows.Button("Camera.MoveLater", Move(index + 1))) : [],
                        PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Camera.AddCueAfter"), choices.Head.Map(_ => CameraNavigation.Start(doc, "Camera.AddCueAfter", Insertion(index + 1, "Camera.AddCueAfter")))),
                        .. stops.Count > 2 ? Seq(CameraRows.Button("Camera.RemovePoint", Removed())) : [],
                    ]) { Gap = Gap.Inner },
                ]) { Gap = Gap.Inner })) {
                Key = key,
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = caption },
            };
        }
    }

    internal static Func<Guid, int, string> CueLabels(DarkroomState room, QueuedRender entry, string key = "Camera.CueAt") {
        HashMap<Guid, string> names = toHashMap(Named(room));
        Option<double> rate = entry.Series.Map(static series => series.Rate);
        return (view, frame) => rate.Map(fps => CueCaption(names.Find(view).IfNone(() => DarkroomWords.Write(LocalText.Culture, "Camera.KeyMissing")), frame, fps, key))
            .IfNone(() => names.Find(view).IfNone(() => DarkroomWords.Write(LocalText.Culture, "Camera.KeyMissing")));
    }

    private static string CueCaption(string name, int frame, double rate, string key)
        => DarkroomWords.Write(LocalText.Culture, key, ("name", name), ("time", CueFormat.Write(s_cueTime, frame / rate)));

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

        return PanelLayout.Section(DarkroomWords.Write(LocalText.Culture, title), [
            new View.Text(path switch {
                AnimationPath.FromPoints { Points.Count: 1 } => DarkroomWords.Write(LocalText.Culture, "Camera.FixedPoint"),
                AnimationPath.FromPoints points => DarkroomWords.Write(LocalText.Culture, "Camera.PointCount", ("count", points.Points.Count)),
                AnimationPath.FromCurve => DarkroomWords.Write(LocalText.Culture, "Camera.LinkedCurve"),
                AnimationPath.FromSamples => DarkroomWords.Write(LocalText.Culture, "Camera.RecordedPath"),
            }) { Role = TypeRole.Note },
            new View.Flex(PhysicalAxis.Horizontal, [
                CameraRows.Button("Camera.ReplacePath", CameraNavigation.Start(doc, title, Rail(doc, target).Bind(Changed))),
                .. path is AnimationPath.FromPoints { Points.Count: 1 } ? [] : Seq(CameraRows.Button("Camera.ReversePath",
                    CameraNavigation.Start(doc, title, Changed(path.ReversedPath())))),
                .. path switch {
                    AnimationPath.FromPoints => Seq(CameraRows.Button("Camera.EditOnModel", ShowModel(room, entry))),
                    AnimationPath.FromCurve linked => Seq(CameraRows.Button("Camera.EditLinkedCurve",
                        CameraNavigation.Start(doc, "Camera.EditLinkedCurve", ShowModel(room, entry) >> EditLinked(linked)))),
                    AnimationPath.FromSamples => [],
                },
            ]) { Gap = Gap.Inner },
            .. path is AnimationPath.FromPoints { Points.Count: > 1 } drawn ? Seq<View>(
                PanelLayout.Setting(DarkroomWords.Write(LocalText.Culture, "Camera.Interpolation"), drawn.Smooth, [false, true],
                    smooth => DarkroomWords.Write(LocalText.Culture, smooth ? "Camera.PathSmooth" : "Camera.PathStraight"), smooth => Changed(drawn with { Smooth = smooth })),
                Points(room, entry, drawn, target, Changed)) : [],
        ]) with { Key = new Key.Named(title).Under(DarkroomInterface.KeyOf(entry.Id)) };
    }

    private static IO<Unit> ShowModel(DarkroomState room, QueuedRender entry)
        => CameraNavigation.Stop(room.Document) >> DarkroomState.Write(room.Document, view => view with { Entry = Some(entry.Id), ShowViewport = true });

    private static View.Opening Points(DarkroomState room, QueuedRender entry, AnimationPath.FromPoints path, bool target, Func<AnimationPath, IO<Unit>> change) {
        Lst<Point3d> points = toList(path.Points);
        int last = points.Count - 1;
        bool closed = points[0] == points[last];
        string rail = target ? "Camera.TargetPath" : "Camera.EyePath";
        return new View.Opening(new View.Text(DarkroomWords.Write(LocalText.Culture, "Camera.EditPoints")) { Role = TypeRole.Label },
            new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, toSeq(points).Take(closed ? last : points.Count).Map<View>((point, index) => {
                string label = DarkroomWords.Write(LocalText.Culture, "Camera.Point", ("index", index + 1));
                int slot = index + 1;
                AnimationPath.FromPoints inserted = path with { Points = toSeq(points.Insert(slot, point)) };
                IO<Unit> Place(string key, int at, AnimationPath.FromPoints proposed) {
                    Fin<AnimationPath.FromPoints> Moved(Point3d position) => proposed.Moved(at, position, room.Document.ModelAbsoluteTolerance);
                    return CameraNavigation.Start(room.Document, key, Picking(room.Document, Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Camera.PlacePoint"), new PointRequest {
                        Base = Some(point), Guide = new() { Elevator = ElevatorMode.FromPlane },
                        Preview = Some<Func<PointMove, Widget>>(move => CameraGuides.RailGuide(Moved(move.At).IfFail(proposed).Points, at, target)),
                    }, pick => ModelPoint(room.Document, pick).Bind(position => IO.lift(Moved(position).Map<AnimationPath>(static moved => moved)).OnMainThread))
                    .Ask(room.Document)).Bind(change));
                }

                return new View.Flex(PhysicalAxis.Horizontal, [
                    new View.Text(label) { Role = TypeRole.Note }.Stretched(PhysicalAxis.Horizontal),
                    CameraRows.Button("Camera.MovePoint", Place("Camera.MovePoint", index, path)),
                    .. Conversions.Present(index < last, CameraRows.Button("Camera.InsertPoint", Place("Camera.InsertPoint", slot, inserted))).ToSeq(),
                    .. Conversions.Present(closed ? index > 0 && last > 3 : last > 1, CameraRows.Button("Camera.RemovePoint",
                        CameraNavigation.Start(room.Document, "Camera.RemovePoint", change(path with { Points = toSeq(points.RemoveAt(index)) })))).ToSeq(),
                ]) { Gap = Gap.Inner };
            })) { Gap = Gap.Inner })) {
            Key = new Key.Named(nameof(Points)).Under(new Key.Named(rail).Under(DarkroomInterface.KeyOf(entry.Id))),
        };
    }

    internal static Seq<View> TimingRows(DarkroomState room, QueuedRender entry, AnimationSeries series) => [
        CameraRows.Number(entry, "Camera.FrameCount", series.Count, Scale.Count.Within(MinimumFrames(series.Sequence.Kind), int.MaxValue),
            count => Changed(room, entry, series with { Sequence = series.Sequence with { Frames = count } })),
        CameraRows.Number(entry, "Camera.FrameRate", series.Rate, new Scale(new Notation.Number { Suffix = " fps" }).Within(1d, 240d),
            rate => Changed(room, entry, series with { Rate = rate })),
    ];

    // --- [EDITS]

    internal static IO<Unit> ChangedKind(DarkroomState room, QueuedRender entry, AnimationKind kind)
        => IO.lift(entry.Series.ToFin(Fault.Of(DarkroomReason.NoAnimation, entry.Label)))
            .Bind(series => Changed(room, entry, series with {
                Sequence = series.Sequence with { Kind = kind, Frames = int.Max(MinimumFrames(kind), series.Count) },
            }));

    private static int MinimumFrames(AnimationKind kind)
        => kind is AnimationKind.Keyframes keys ? keys.Cues.Count : 2;

    private static IO<Unit> Validated(RhinoDoc doc, QueuedRender entry, CameraView camera, AnimationSeries series)
        => from track in entry.Track(doc, series, camera)
           let checks = int.Min(track.Count, int.CreateChecked(double.Ceiling(Math.Tau / RhinoMath.DefaultAngleTolerance)))
           from valid in IO.lift(toSeq(Enumerable.Range(0, checks)).Traverse(index =>
               track.Frame((int)((long)index * (track.Count - 1) / int.Max(1, checks - 1))).Bind(entry.OutputCamera)).As())
           select unit;

    internal static IO<Unit> Changed(DarkroomState room, QueuedRender entry, AnimationSeries series, Option<CameraView> current = default)
        => from stopped in CameraNavigation.Stop(room.Document)
           from original in CameraRows.ViewportSource(entry.View) && series.Opening.IsNone && series.Moves
               ? entry.SourceCamera(room.Document).Map(Some) : IO.pure(series.Opening)
           from opening in current.Match(Some: IO.pure, None: () => entry.Camera(room.Document))
           let proposal = series with { Opening = original }
           from valid in Validated(room.Document, entry, opening, proposal)
           from saved in ViewRows.Changed(room.Document, entry.Id, DarkroomWords.Write(LocalText.Culture, "Camera.ChangeMotion"), held => Fault.Unless(
               held.Series == entry.Series && held.View == entry.View && held.SourceId == entry.SourceId && held.Framing == entry.Framing, RhinoReason.Mismatched, entry.Label)
               .Map(_ => held with { Series = Some(proposal) }))
           from presented in CameraNavigation.Retimed(room.Document, entry, proposal)
           select unit;

    internal static IO<Unit> Timed(DarkroomState room, QueuedRender entry, AnimationSeries series)
        => CameraNavigation.Start(room.Document, "Camera.Timing",
            Answer(room.Document, new Question<Timing>(DarkroomWords.Write(LocalText.Culture, "Camera.Timing"), new Timing(series.Count, series.Rate),
                Rasm.Skia.Interfaces.Group.Derived<Timing>()) { Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")) })
                .Bind(timing => Changed(room, entry, series with {
                    Rate = timing.Rate,
                    Sequence = series.Sequence with { Frames = timing.Frames },
                })));
}
