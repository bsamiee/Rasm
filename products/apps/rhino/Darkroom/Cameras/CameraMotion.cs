using System.ComponentModel.DataAnnotations;
using Darkroom.Queue;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Darkroom.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraMotion {
    private sealed record Timing([property: Range(2, int.MaxValue)] int Frames, [property: Range(1d, 240d)] double Rate);

    private static readonly Seq<bool> s_rails = [false, true];
    private static readonly Notation.Time s_cueTime = new(NodaTime.Duration.FromMilliseconds(1));

    private static QuantityFormat CueFormat => new(LocalText.Culture);

    // --- [CREATION]

    internal static IO<Unit> Add(Workspace workspace, Option<QueuedRender> existing)
        => CameraNavigation.Start(workspace.Document, "Camera.AddMotion",
            from method in Offered<(QueuedRender Entry, CameraView Camera), AnimationKind>(workspace.Document, "Camera.AddMotion", [
                ("AddView.Turntable", input => IO.lift<AnimationKind>(() =>
                    new AnimationKind.Orbit(input.Camera.In(workspace.Document.ModelUnits).Pose.Target, Vector3d.ZAxis, double.Tau)).OnMainThread),
                ("Camera.Connect", input => Connect(workspace.Document, input.Entry.SourceId).Map<AnimationKind>(static keys => keys)),
                ("AddView.FlyThrough", _ => Rail(workspace.Document, target: false).Map<AnimationKind>(static path => new AnimationKind.Flythrough(path))),
                ("Camera.AimAlongPath", _ => from eye in Rail(workspace.Document, target: false)
                    from aim in Rail(workspace.Document, target: true)
                    select (AnimationKind)new AnimationKind.CameraAndTarget(eye, aim)),
            ])
            from stopped in CameraNavigation.Stop(workspace.Document)
            let entry = existing.IfNone(() => QueuedRender.Of(new RenderView.Active()))
            from camera in entry.Camera(workspace.Document)
            from authored in method((entry, camera))
            from nativeFrames in use(Calls.Of(() => workspace.Document.AnimationProperties))
                .Map(static held => held.FrameCount).Bracket().OnMainThread
            let inherited = entry.Series
            let sequence = new AnimationSequence(authored, int.Max(MinimumFrames(authored), inherited.Map(static series => series.Count)
                .IfNone(nativeFrames > 1 ? nativeFrames : 96)), None, None, None, AnimationQuality.Rendered)
            let series = inherited.Map(value => value with { Sequence = sequence }).IfNone(() => new AnimationSeries(sequence))
            from saved in existing.IsSome ? Changed(workspace, entry, series, Some(camera))
                : Validated(workspace.Document, entry, camera, series).Bind(_ => ViewRows.SavedCamera(workspace,
                    new ViewportTarget.Active(), Some(camera), Some(series)))
            select saved);

    private static IO<T> Answer<T>(RhinoDoc doc, Question<T> question) where T : notnull
        => FinishingPanel.Interface.Show(doc).Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(answer => answer.Match(Some: IO.pure, None: () => IO.fail<T>(Errors.Cancelled)));

    private static IO<T> Choice<T>(RhinoDoc doc, string key, T initial, Seq<T> options, Func<T, Item<T>> face) where T : notnull
        => Answer(doc, PanelLayout.Choices(key, initial, options, face));

    private static Seq<(Guid Id, string Name)> Named(Workspace workspace)
        => workspace.Queue.Sources.Choose(static source => source.View is RenderView.Named { View: var name }
            ? source.Id.Map(id => (Id: id, Name: name)) : None).Strict();

    private static IO<AnimationKind.Keyframes> Connect(RhinoDoc doc, Option<Guid> source)
        => from rows in NamedViews.Table.Entries(doc).OnMainThread
           let names = rows.Choose(static row => row.Id.Map(id => (Id: id, row.Name))).Strict()
           from enough in IO.lift(Fault.Unless(!names.IsEmpty, RhinoReason.Missing, Wording.Write(LocalText.Culture, "Camera.NeedNamedView")))
           let first = source.Filter(id => names.Exists(name => name.Id == id)).IfNone(() => names[0].Id)
           let last = names.Find(row => row.Id != first).Map(static row => row.Id).IfNone(first)
           let ids = names.Map(static row => row.Id).Strict()
           from pair in Answer(doc, new Question<(Guid Start, Guid End)>(Wording.Write(LocalText.Culture, "Camera.Connect"), (first, last), new Group<(Guid Start, Guid End)>(
               PanelLayout.ChoiceField<(Guid Start, Guid End), Guid>("Camera.FirstView", static pair => pair.Start, static (pair, id) => (id, pair.End), ids, id => NamedItem(names, id)),
               PanelLayout.ChoiceField<(Guid Start, Guid End), Guid>("Camera.LastView", static pair => pair.End, static (pair, id) => (pair.Start, id), ids, id => NamedItem(names, id)))) {
               Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")),
           })
           select new AnimationKind.Keyframes([new CameraCue(pair.Start), new CameraCue(pair.End)]);

    private static Item<Guid> NamedItem(Seq<(Guid Id, string Name)> names, Guid id)
        => new(names.Find(row => row.Id == id).Map(static row => row.Name).IfNone(() => Wording.Write(LocalText.Culture, "Camera.KeyMissing")));

    private static IO<Func<T, IO<TResult>>> Offered<T, TResult>(RhinoDoc doc, string key, Seq<(string Caption, Func<T, IO<TResult>> Work)> choices)
        => Choice(doc, key, choices[0], choices, static option => new Item<(string Caption, Func<T, IO<TResult>> Work)>(Wording.Write(LocalText.Culture, option.Caption)))
            .Map(static option => option.Work);

    private static IO<CameraPath> Rail(RhinoDoc doc, bool target)
        => Offered(doc, target ? "Camera.TargetPath" : "Camera.EyePath", [
               ("Camera.DrawPath", _ => Prompt.Of(Wording.Write(LocalText.Culture, target ? "Camera.DrawAimRail" : "Camera.DrawEyeRail"),
                   ShapeRequest.Polyline(static getter => getter.MinPointCount = 2), polyline => Viewports.With(doc, new ViewportTarget.Active(), row => IO.lift(() =>
                       Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && polyline.IsValid, RhinoReason.Invalid, Wording.Write(LocalText.Culture, "Camera.ModelPath"))
                           .Map<CameraPath>(_ => new CameraPath.FromPoints(toSeq(polyline.IsClosed ? polyline.Take(polyline.Count - 1) : polyline)) { Smooth = true, Closed = polyline.IsClosed })))).Ask(doc)),
               ("Camera.LinkCurve", _ => Prompt.Of(Wording.Write(LocalText.Culture, target ? "Camera.ChooseAimRail" : "Camera.ChooseRail"),
                   new ObjectRequest(ObjectType.Curve) {
                       PreSelect = true, DeselectAllBeforePostSelect = false,
                       Filter = Some<GetObjectGeometryFilter>(static (owner, geometry, _) => owner is CurveObject
                           && owner.Attributes.Space is ActiveSpace.ModelSpace && geometry is Curve),
                   }, static picks => IO.lift(Fault.Unless(picks.Count is 1, RhinoReason.Mismatched, (ObjectType.Curve, picks.Count))
                       .Map<CameraPath>(_ => new CameraPath.FromCurve(picks[0].ObjectId)))).Ask(doc)),
               .. target ? Seq<(string Caption, Func<Unit, IO<CameraPath>> Work)>(("Camera.AimPoint", _ => Prompt.Of(Wording.Write(LocalText.Culture, "AddView.CameraTarget"),
                   new PointRequest { Guide = new() { Elevator = ElevatorMode.FromPlane } },
                   pick => ModelPoint(doc, pick).Map<CameraPath>(static point => new CameraPath.FromPoints([point]))).Ask(doc))) : [],
           ]).Bind(operation => Picking(doc, operation(unit)));

    private static IO<Point3d> ModelPoint(RhinoDoc doc, PointPick pick)
        => Viewports.With(doc, pick.View.Map(static view => view.Viewport).IfNone(static () => new ViewportTarget.Active()), row =>
            IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport).Equals(Space.Model) && pick.Point.IsValid, RhinoReason.Invalid, pick.Point)
                .Map(_ => pick.Point)));

    internal static IO<T> Picking<T>(RhinoDoc doc, IO<T> pick)
        => Workspace.PickingCamera(doc, MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> pick);

    // --- [ROWS]

    internal static Seq<View> Rows(Workspace workspace, QueuedRender entry, AnimationSeries series)
        => series.Sequence.Kind switch {
            AnimationKind.Keyframes keys => [
                PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Interpolation"), keys.Interpolation, toSeq(Enum.GetValues<CameraInterpolation>()),
                    static kind => Wording.Write(LocalText.Culture, kind switch {
                        CameraInterpolation.Spline => "Camera.InterpolationSpline",
                        CameraInterpolation.RelativePose => "Camera.InterpolationPose",
                    }),
                    kind => CameraNavigation.Start(workspace.Document, "Camera.Interpolation", ChangedKind(workspace, entry, keys with { Interpolation = kind }))),
                .. KeyRows(workspace, entry, series, keys),
            ],
            AnimationKind.Flythrough flight => [
                .. CameraGuides.RailAt(flight, target: false).Map(rail => PathRow(workspace, entry, rail, target: false)).ToSeq(),
                new View.Flex(PhysicalAxis.Horizontal, [
                    CameraRows.Number(entry, "Camera.LookAhead", flight.LookAhead.IfNone(1d / series.Count),
                        Scale.Percent.Within(0.01d, 0.99d), share => ChangedKind(workspace, entry, flight with { LookAhead = Some(share), RecordedTargets = None })),
                    .. flight.LookAhead.Map(_ => CameraRows.Button("Camera.ResetLookAhead",
                        CameraNavigation.Start(workspace.Document, "Camera.ResetLookAhead", ChangedKind(workspace, entry, flight with { LookAhead = None })))).ToSeq(),
                ]) { Gap = Gap.Inner },
            ],
            AnimationKind.CameraAndTarget rails => s_rails.Choose(target => CameraGuides.RailAt(rails, target)
                .Map(rail => PathRow(workspace, entry, rail, target))),
            AnimationKind.Orbit orbit => OrbitRows(workspace, entry, orbit),
            AnimationKind.Turntable => [new View.Text(Wording.Write(LocalText.Culture, "AddView.Turntable")) { Role = TypeRole.Note }],
            AnimationKind.Sun => [],
        };

    private static Seq<View> OrbitRows(Workspace workspace, QueuedRender entry, AnimationKind.Orbit orbit) {
        RhinoDoc doc = workspace.Document;
        IO<Unit> Changed(AnimationKind.Orbit next) => ChangedKind(workspace, entry, next);
        return [
            new View.Flex(PhysicalAxis.Horizontal,
                CameraRows.Button("Camera.OrbitPivot", CameraNavigation.Start(doc, "Camera.OrbitPivot", Picking(doc, Prompt.Of(Wording.Write(LocalText.Culture, "Camera.OrbitPivot"),
                    new PointRequest { Base = Some(orbit.Pivot), Guide = new() { Elevator = ElevatorMode.FromPlane } },
                    pick => ModelPoint(doc, pick)).Ask(doc)).Bind(point => Changed(orbit with { Pivot = point })))),
                CameraRows.Button("Camera.OrbitReverse", CameraNavigation.Start(doc, "Camera.OrbitReverse", Changed(orbit with { Sweep = -orbit.Sweep })))) { Gap = Gap.Inner },
            CameraRows.Number(entry, "Camera.OrbitSweep", orbit.Sweep, Scale.Angle.Within(-double.Tau, double.Tau), sweep => Changed(orbit with { Sweep = sweep })),
        ];
    }

    private static Seq<View> KeyRows(Workspace workspace, QueuedRender entry, AnimationSeries series, AnimationKind.Keyframes keys) {
        RhinoDoc doc = workspace.Document;
        Seq<(Guid Id, string Name)> names = Named(workspace);
        Seq<Guid> choices = names.Map(static row => row.Id).Strict();
        Lst<CameraCue> stops = toList(keys.Cues);
        Seq<Option<Easing>> paces = [Some(Easing.Linear), Some(Easing.EaseIn), Some(Easing.EaseOut), Some(Easing.EaseInOut), None];
        Option<Seq<int>> schedule = keys.Schedule(series.Count).ToOption().Map(static cues => cues.Map(static cue => cue.Frame));
        Seq<int> cuts = KeyPlanSnapshot.Held(workspace).Map(plan => plan.Cuts(entry.Id)).IfNone([]);
        IO<Unit> Changed(Lst<CameraCue> next) => ChangedKind(workspace, entry, keys with { Cues = toSeq(next) });
        IO<Unit> Insertion(int index, string key) => Choice(doc, key, choices[0], choices, id => NamedItem(names, id)).Bind(next => Changed(stops.Insert(index, new CameraCue(next))));
        return [
            .. toSeq(stops).Map(CueRow),
            PanelLayout.Button(Wording.Write(LocalText.Culture, "Camera.AddView"), choices.Head.Map(_ => CameraNavigation.Start(doc, "Camera.AddView",
                Insertion(stops.Count, "Camera.AddView"))).ToFin(Wording.Reason(LocalText.Culture, "Refusal.Camera.NoView"))),
        ];

        static string Pace(Option<Easing> pacing) => Wording.Write(LocalText.Culture, pacing.Match(
            Some: ease => ease == Easing.EaseIn ? "Camera.PaceIn"
                : ease == Easing.EaseOut ? "Camera.PaceOut" : ease == Easing.EaseInOut ? "Camera.PaceInOut" : "Camera.PaceLinear",
            None: static () => "Camera.PaceHold"));

        View CueRow(CameraCue cue, int index) {
            int last = stops.Count - 1;
            string name = NamedItem(names, cue.View).Name;
            Key key = PanelInterface.KeyOf(cue.Occurrence).Under(new Key.Named(nameof(KeyRows)).Under(PanelInterface.KeyOf(entry.Id)));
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
                    PanelLayout.Button(Wording.Write(LocalText.Culture, "Views.Stand"), frame.Map(_ => CameraNavigation.Seek(doc, entry, cue.Occurrence)).ToFin(Wording.Reason(LocalText.Culture, "Refusal.Camera.NoFrame")),
                        frame.Map(at => CueCaption(name, at, series.Rate, "Camera.VisitCue"))),
                    .. frame.Filter(at => cuts.Exists(cut => cut == at)).Map(at => CameraRows.Button("Camera.BeforeCut",
                        CameraNavigation.Seek(doc, entry, at - 1))).ToSeq(),
                    PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.ReplaceView"), cue.View, choices, id => NamedItem(names, id).Name,
                        id => Apply(cue with { View = id })),
                    .. Conversions.Present(index < last, PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Departure"), cue.Departure,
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
                        PanelLayout.Button(Wording.Write(LocalText.Culture, "Camera.AddCueAfter"), choices.Head.Map(_ => CameraNavigation.Start(doc, "Camera.AddCueAfter", Insertion(index + 1, "Camera.AddCueAfter"))).ToFin(Wording.Reason(LocalText.Culture, "Refusal.Camera.NoView"))),
                        .. stops.Count > 2 ? Seq(CameraRows.Button("Camera.RemovePoint", Removed())) : [],
                    ]) { Gap = Gap.Inner },
                ]) { Gap = Gap.Inner })) {
                Key = key,
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = caption },
            };
        }
    }

    internal static Func<Guid, int, string> CueLabels(Workspace workspace, QueuedRender entry, string key = "Camera.CueAt") {
        HashMap<Guid, string> names = toHashMap(Named(workspace));
        Option<double> rate = entry.Series.Map(static series => series.Rate);
        return (view, frame) => rate.Map(fps => CueCaption(names.Find(view).IfNone(() => Wording.Write(LocalText.Culture, "Camera.KeyMissing")), frame, fps, key))
            .IfNone(() => names.Find(view).IfNone(() => Wording.Write(LocalText.Culture, "Camera.KeyMissing")));
    }

    private static string CueCaption(string name, int frame, double rate, string key)
        => Wording.Write(LocalText.Culture, key, ("name", name), ("time", CueFormat.Write(s_cueTime, frame / rate)));

    private static View PathRow(Workspace workspace, QueuedRender entry, (CameraPath Path, Func<CameraPath, AnimationKind> Replace) rail, bool target) {
        RhinoDoc doc = workspace.Document;
        (CameraPath path, Func<CameraPath, AnimationKind> kind) = CameraGuides.Planned(rail);
        bool planned = workspace.View.PlanPath.Exists(held => held == (entry.Id, target));
        string title = target ? "Camera.TargetPath" : "Camera.EyePath";
        IO<Unit> Changed(CameraPath next) => ChangedKind(workspace, entry, kind(next));
        IO<Unit> EditLinked(CameraPath.FromCurve path)
            => IO.lift(() => path.Find(doc).Bind(curve => Fault.Unless(curve.EnableEditPointGrips() || curve.EnableGrips(Guid.Empty),
                RhinoReason.Declined, path.CurveId)).Map(_ => {
                    RhinoApp.SetFocusToMainWindow(doc);
                    doc.Views.Redraw();
                    return unit;
                })).OnMainThread;

        return PanelLayout.Section(Wording.Write(LocalText.Culture, title), [
            new View.Text(path switch {
                CameraPath.FromPoints { Points.Count: 1 } => Wording.Write(LocalText.Culture, "Camera.FixedPoint"),
                CameraPath.FromPoints points => Wording.Write(LocalText.Culture, "Camera.PointCount", ("count", points.Points.Count)),
                CameraPath.FromCurve => Wording.Write(LocalText.Culture, "Camera.LinkedCurve"),
                CameraPath.FromSamples or CameraPath.AboveGround => Wording.Write(LocalText.Culture, "Camera.RecordedPath"),
            }) { Role = TypeRole.Note },
            .. path is CameraPath.FromPoints { Points.Count: 1 } ? [] : Ground(workspace, entry, rail),
            new View.Flex(PhysicalAxis.Horizontal, [
                CameraRows.Button("Camera.ReplacePath", CameraNavigation.Start(doc, title, Rail(doc, target).Bind(Changed))),
                .. path is CameraPath.FromPoints { Points.Count: 1 } ? [] : Seq(CameraRows.Button("Camera.ReversePath",
                    CameraNavigation.Start(doc, title, Changed(path.ReversedPath())))),
                .. path switch {
                    CameraPath.FromPoints points => [
                        CameraRows.Button("Camera.EditOnModel", ShowModel(workspace, entry)),
                        .. Conversions.Present(points.Points.Count > 1, CameraRows.Button(planned ? "Camera.EndPlanEdit" : "Camera.EditOnPlan",
                            Workspace.Write(doc, view => view with { PlanPath = Conversions.Present(!planned, (entry.Id, target)) }))).ToSeq(),
                    ],
                    CameraPath.FromCurve linked => Seq(CameraRows.Button("Camera.EditLinkedCurve",
                        CameraNavigation.Start(doc, "Camera.EditLinkedCurve", ShowModel(workspace, entry) >> EditLinked(linked)))),
                    CameraPath.FromSamples or CameraPath.AboveGround => [],
                },
            ]) { Gap = Gap.Inner },
            .. path is CameraPath.FromPoints { Points.Count: > 1 } drawn ? Seq(
                PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Interpolation"), drawn.Smooth, [false, true],
                    smooth => Wording.Write(LocalText.Culture, smooth ? "Camera.PathSmooth" : "Camera.PathStraight"), smooth => Changed(drawn with { Smooth = smooth })),
                Points(workspace, entry, drawn, target, Changed)) : [],
        ]) with { Key = new Key.Named(title).Under(PanelInterface.KeyOf(entry.Id)) };
    }

    private static Seq<View> Ground(Workspace workspace, QueuedRender entry, (CameraPath Path, Func<CameraPath, AnimationKind> Replace) rail) {
        RhinoDoc doc = workspace.Document;
        LengthUnit unit = doc.ModelUnits;
        IO<Unit> Changed(CameraPath next) => ChangedKind(workspace, entry, rail.Replace(next));
        View Chosen(string key, Func<Seq<Guid>, CameraPath> over) => CameraRows.Button(key, CameraNavigation.Start(doc, key, Picking(doc,
            Prompt.Of(Wording.Write(LocalText.Culture, "Camera.PickGround"), new ObjectRequest(ObjectType.Surface | ObjectType.Brep | ObjectType.Extrusion | ObjectType.SubD | ObjectType.Mesh) {
                End = new SelectionEnd.OnEnter(),
            }).Ask(doc)).Bind(picks => Changed(over(picks.Map(static pick => pick.ObjectId).Distinct().Strict())))));
        View Measured(string key, double value, Func<double, CameraPath> changed) => CameraRows.Number(entry, key, Quantities.From(value, unit), Scale.Length.Above(double.BitIncrement(0d)),
            length => Changed(changed(Quantities.As(length, unit))));
        return rail.Path is CameraPath.AboveGround walk ? [
            Measured("Camera.EyeHeight", walk.Height, height => walk with { Height = height }),
            Measured("Camera.StepSmoothing", walk.Stride, stride => walk with { Stride = stride }),
            new View.Flex(PhysicalAxis.Horizontal,
                Chosen("Camera.ChangeGround", ground => walk with { Ground = ground }),
                CameraRows.Button("Camera.LeaveGround", CameraNavigation.Start(doc, "Camera.LeaveGround", Changed(walk.Plan)))) { Gap = Gap.Inner },
        ] : [Chosen("Camera.WalkOnGround", ground => new CameraPath.AboveGround(rail.Path, ground,
            Quantities.As(UnitsNet.Length.FromMeters(1.65d), unit), Quantities.As(UnitsNet.Length.FromMeters(0.75d), unit)))];
    }

    private static IO<Unit> ShowModel(Workspace workspace, QueuedRender entry)
        => CameraNavigation.Stop(workspace.Document) >> Workspace.Write(workspace.Document, view => view with { Entry = Some(entry.Id), ShowViewport = true });

    private static View.Opening Points(Workspace workspace, QueuedRender entry, CameraPath.FromPoints path, bool target, Func<CameraPath, IO<Unit>> change) {
        Lst<Point3d> points = toList(path.Points);
        int last = points.Count - 1;
        bool closed = points[0] == points[last];
        string rail = target ? "Camera.TargetPath" : "Camera.EyePath";
        return new View.Opening(new View.Text(Wording.Write(LocalText.Culture, "Camera.EditPoints")) { Role = TypeRole.Label },
            new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, toSeq(points).Take(closed ? last : points.Count).Map<View>((point, index) => {
                string label = Wording.Write(LocalText.Culture, "Camera.Point", ("index", index + 1));
                int slot = index + 1;
                CameraPath.FromPoints inserted = path with { Points = toSeq(points.Insert(slot, point)) };
                IO<Unit> Place(string key, int at, CameraPath.FromPoints proposed) {
                    Fin<CameraPath.FromPoints> Moved(Point3d position) => proposed.Moved(at, position, workspace.Document.ModelAbsoluteTolerance);
                    return CameraNavigation.Start(workspace.Document, key, Picking(workspace.Document, Prompt.Of(Wording.Write(LocalText.Culture, "Camera.PlacePoint"), new PointRequest {
                        Base = Some(point), Guide = new() { Elevator = ElevatorMode.FromPlane },
                    }.Previewed(move => CameraGuides.RailGuide(Moved(move.At).IfFail(proposed).Points, at, target)), pick => ModelPoint(workspace.Document, pick).Bind(position => IO.lift(Moved(position).Map<CameraPath>(static moved => moved)).OnMainThread))
                    .Ask(workspace.Document)).Bind(change));
                }

                return new View.Flex(PhysicalAxis.Horizontal, [
                    new View.Text(label) { Role = TypeRole.Note }.Stretched(PhysicalAxis.Horizontal),
                    CameraRows.Button("Camera.MovePoint", Place("Camera.MovePoint", index, path)),
                    .. Conversions.Present(index < last, CameraRows.Button("Camera.InsertPoint", Place("Camera.InsertPoint", slot, inserted))).ToSeq(),
                    .. Conversions.Present(closed ? index > 0 && last > 3 : last > 1, CameraRows.Button("Camera.RemovePoint",
                        CameraNavigation.Start(workspace.Document, "Camera.RemovePoint", change(path with { Points = toSeq(points.RemoveAt(index)) })))).ToSeq(),
                ]) { Gap = Gap.Inner };
            })) { Gap = Gap.Inner })) {
            Key = new Key.Named(nameof(Points)).Under(new Key.Named(rail).Under(PanelInterface.KeyOf(entry.Id))),
            Style = StyleRole.Button,
        };
    }

    internal static Seq<View> TimingRows(Workspace workspace, QueuedRender entry, AnimationSeries series) => [
        CameraRows.Number(entry, "Camera.FrameCount", series.Count, Scale.Count.Within(MinimumFrames(series.Sequence.Kind), int.MaxValue),
            count => Changed(workspace, entry, series with { Sequence = series.Sequence with { Frames = count } })),
        CameraRows.Number(entry, "Camera.FrameRate", series.Rate, new Scale(new Notation.Number { Suffix = " fps" }).Within(1d, 240d),
            rate => Changed(workspace, entry, series with { Rate = rate })),
    ];

    // --- [EDITS]

    internal static IO<Unit> ChangedKind(Workspace workspace, QueuedRender entry, AnimationKind kind)
        => IO.lift(entry.Series.ToFin(Fault.Of(FinishingReason.NoAnimation, entry.Label)))
            .Bind(series => Changed(workspace, entry, series with {
                Sequence = series.Sequence with { Kind = kind, Frames = int.Max(MinimumFrames(kind), series.Count) },
            }));

    private static int MinimumFrames(AnimationKind kind)
        => kind is AnimationKind.Keyframes keys ? keys.Cues.Count : 2;

    private static IO<Unit> Validated(RhinoDoc doc, QueuedRender entry, CameraView camera, AnimationSeries series)
        => from motion in entry.Motion(doc, series, camera)
           let checks = int.Min(motion.Count, int.CreateChecked(double.Ceiling(Math.Tau / RhinoMath.DefaultAngleTolerance)))
           from valid in IO.lift(toSeq(Enumerable.Range(0, checks)).Traverse(index =>
               motion.Frame((int)((long)index * (motion.Count - 1) / int.Max(1, checks - 1))).Bind(entry.OutputCamera)).As())
           select unit;

    internal static IO<Unit> Changed(Workspace workspace, QueuedRender entry, AnimationSeries series, Option<CameraView> current = default)
        => from stopped in CameraNavigation.Stop(workspace.Document)
           from original in CameraRows.ViewportSource(entry.View) && series.Opening.IsNone && series.Moves
               ? entry.SourceCamera(workspace.Document).Map(Some) : IO.pure(series.Opening)
           from opening in current.Match(Some: IO.pure, None: () => entry.Camera(workspace.Document))
           let proposal = series with { Opening = original }
           from valid in Validated(workspace.Document, entry, opening, proposal)
           from saved in ViewRows.Changed(workspace.Document, entry.Id, Wording.Write(LocalText.Culture, "Camera.ChangeMotion"), held => Fault.Unless(
               held.Series == entry.Series && held.View == entry.View && held.SourceId == entry.SourceId && held.Framing == entry.Framing, RhinoReason.Mismatched, entry.Label)
               .Map(_ => held with { Series = Some(proposal) }))
           from presented in CameraNavigation.Retimed(workspace.Document, entry, proposal)
           select unit;

    internal static IO<Unit> Timed(Workspace workspace, QueuedRender entry, AnimationSeries series)
        => CameraNavigation.Start(workspace.Document, "Camera.Timing",
            Answer(workspace.Document, new Question<Timing>(Wording.Write(LocalText.Culture, "Camera.Timing"), new Timing(series.Count, series.Rate),
                Rasm.Editing.Fields.Group.Derived<Timing>()) { Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")) })
                .Bind(timing => Changed(workspace, entry, series with {
                    Rate = timing.Rate,
                    Sequence = series.Sequence with { Frames = timing.Frames },
                })));
}
