using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rhino;

namespace Darkroom.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraRows {
    private static readonly Notation.Time s_cueTime = new(NodaTime.Duration.FromMilliseconds(1));
    private static readonly Seq<(string Key, Option<Easing> Pace)> s_paces = [
        ("Camera.PaceLinear", Easing.Linear), ("Camera.PaceIn", Easing.EaseIn), ("Camera.PaceOut", Easing.EaseOut), ("Camera.PaceInOut", Easing.EaseInOut), ("Camera.PaceHold", None),
    ];

    internal static Messages Words { get; } = Wording.Catalog.Scoped("Camera.Setting");

    // --- [WORDS]

    private static string Timed(double seconds) => new QuantityFormat(LocalText.Culture).Write(s_cueTime, seconds);

    internal static Seq<Guid> NamedViews(Workspace workspace)
        => workspace.Queue.Sources.Choose(static source => source.View is RenderView.Named ? source.Id : None).Strict();

    internal static string NameOf(Workspace workspace, Guid view)
        => workspace.Queue.Sources.Find(source => source.Id == Some(view)).Bind(static source => source.View is RenderView.Named named ? Some(named.View) : None)
            .IfNone(static () => Wording.Write(LocalText.Culture, "Camera.KeyMissing"));

    internal static string CueLabel(Workspace workspace, QueuedRender entry, ScheduledCue cue, string key = "Camera.CueAt") {
        string name = NameOf(workspace, cue.Cue.View);
        return entry.Series.Map(series => Wording.Write(LocalText.Culture, key, ("name", name), ("time", Timed(cue.Frame / series.Rate)))).IfNone(name);
    }

    internal static string Source(RenderView source)
        => source switch {
            RenderView.Active => Wording.Write(LocalText.Culture, "Camera.Active"),
            RenderView.Specific { Viewport: var name } => Wording.Write(LocalText.Culture, "Camera.Viewport", ("name", name)),
            RenderView.Named { View: var name } => Wording.Write(LocalText.Culture, "Camera.Named", ("name", name)),
            RenderView.Snapshot { State: var name } => Wording.Write(LocalText.Culture, "Camera.Snapshot", ("name", name)),
        };

    internal static string Projection(CameraView camera)
        => Wording.Write(LocalText.Culture, camera.Pose.Lens switch {
            CameraLens.Parallel => "Camera.Parallel",
            CameraLens.Perspective => "Camera.Perspective",
            CameraLens.TwoPoint => "Camera.TwoPoint",
        });

    // --- [CONTROLS]

    internal static View Button(string key, IO<Unit> run) => PanelLayout.Button(Wording.Write(LocalText.Culture, key), run);

    private static View Started(RhinoDoc doc, string key, IO<Unit> run) => Button(key, CameraNavigation.Start(doc, key, run));

    private static Seq<View> Settings<T>(Workspace workspace, Key owner, T held, Seq<Property<T>> settings, Func<T, IO<Unit>> write) where T : notnull
        => PanelLayout.Settings(held, settings, owner, Words, RhinoQuantities.Of(workspace.Document),
            Some<Func<string, Func<T, Fin<T>>, IO<Unit>>>((_, change) => IO.lift(() => change(held)).Bind(write)));

    private static Seq<View> Steps<T>(Workspace workspace, QueuedRender entry, T held, Seq<(string Name, Func<T, Option<AnimationKind>> Change)> steps)
        => steps.Choose(step => step.Change(held).Map(next => PanelLayout.Button(Words.Localized(LocalText.Culture, step.Name),
            CameraNavigation.Start(workspace.Document, "Camera.ChangeMotion", CameraMotion.Changed(workspace, entry, next)))));

    // --- [SECTION]

    internal static View Section(Workspace workspace, QueuedRender entry) {
        RhinoDoc doc = workspace.Document;
        (Option<Guid> Id, RenderView View) current = (entry.SourceId, entry.View);
        Option<AnimationSeries> motion = entry.Series.Filter(static series => series.Moves);
        return PanelLayout.Section(Wording.Write(LocalText.Culture, "Camera.Title"), [
            PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Source"), current, workspace.Queue.Sources, source =>
                workspace.Queue.Sources.Exists(available => available == source) ? Source(source.View)
                : Wording.Write(LocalText.Culture, "Camera.SourceMissing", ("name", Source(source.View))),
                source => CameraMotion.Linked(doc, entry, source.View, source.Id)),
            .. PlannedCameras(workspace)(entry).Map(camera => Framing(workspace, entry, camera)).ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, [
                Button("Camera.Freeze", CameraMotion.Frozen(doc, entry)),
                .. entry.Framing.Map(_ => Button("Camera.ResetLens", CameraMotion.Edited(doc, entry.Id, "Camera.ResetLens", static held => held with { Framing = None }))).ToSeq(),
            ]) { Gap = Gap.Inner },
            Button(entry.Series.IsSome ? "Camera.ChangeMotion" : "Camera.AddMotion", CameraMotion.Add(workspace, Some(entry))),
            .. motion.Map(series => new View.Flex(PhysicalAxis.Vertical, [
                .. Conversions.Present(CameraMotion.FollowsViewport(entry.View), Started(doc, "Camera.Rebase", CameraMotion.Rebased(workspace, entry, series))).ToSeq(),
                .. Moving(workspace, entry, series, CameraMotion.Settings(series.Sequence.Kind)),
                .. Steps(workspace, entry, series.Sequence.Kind, CameraMotion.Steps),
                .. series.Sequence.Kind.Paths().Map(path => PathSection(workspace, entry, series, path)),
                .. series.Sequence.Kind switch {
                    AnimationKind.Keyframes keys => Cues(workspace, entry, keys),
                    AnimationKind.Orbit orbit => Seq(Started(doc, "Camera.OrbitPivot", CameraMotion.Picking(doc, CameraMotion.Point(doc, "Camera.OrbitPivot",
                        new PointRequest { Base = Some(orbit.Pivot) })).Bind(point => CameraMotion.Changed(workspace, entry, orbit with { Pivot = point })))),
                    AnimationKind.Turntable => Seq<View>(PanelLayout.Note(Wording.Write(LocalText.Culture, "AddView.Turntable"))),
                    AnimationKind.Flythrough or AnimationKind.CameraAndTarget or AnimationKind.Sun => [],
                },
                .. CameraNavigation.Controls(workspace, entry, series),
                .. Moving(workspace, entry, series, CameraMotion.Timing),
                Button("Camera.RemoveMotion", CameraMotion.Stilled(doc, entry.Id)),
            ]) { Gap = Gap.Inner }).ToSeq(),
        ], motion.Map<View>(static series => PanelLayout.Note(Wording.Write(LocalText.Culture, "Camera.Length",
            ("duration", Timed(series.Duration.TotalSeconds)), ("rate", series.Rate))))) with {
            Key = new Key.Named(nameof(CameraRows)).Under(PanelInterface.KeyOf(entry.Id)),
        };
    }

    private static Seq<View> Moving(Workspace workspace, QueuedRender entry, AnimationSeries series, Seq<Property<AnimationSeries>> settings)
        => Settings(workspace, PanelInterface.KeyOf(entry.Id), series, settings, next => CameraMotion.Changed(workspace, entry, next));

    // --- [FRAMING]

    internal static Func<QueuedRender, Option<CameraView>> PlannedCameras(Workspace workspace) {
        HashMap<Key, CameraView> planned = toHashMap(KeyPlanSnapshot.Held(workspace).ToSeq().Bind(static plan => plan.Cameras).Map(static camera => (camera.Key, camera.Camera)));
        return entry => planned.Find(PanelInterface.KeyOf(entry.Id)) || workspace.Picture.LiveCamera.Filter(_ => entry.View is RenderView.Active && entry.Opening.IsNone);
    }

    private static View.Flex Framing(Workspace workspace, QueuedRender entry, CameraView camera) {
        Seq<CameraMeasure> measures = toSeq(Enum.GetValues<CameraMeasureAxis>())
            .Bind(axis => Seq<CameraMeasure>(new CameraMeasure.FieldOfView(axis), new CameraMeasure.Extent(axis, camera.Unit)))
            .Add(new CameraMeasure.FocalLength()).Filter(measure => measure.Of(camera).IsSome).Strict();
        CameraMeasure selected = entry.Framing.Map(static held => held.Measure).Filter(held => measures.Exists(measure => measure == held)).IfNone(() => measures[0]);
        IO<Unit> Framed(CameraFraming framing) => IO.lift(framing.Apply(camera)).Bind(_ => CameraMotion.Edited(workspace.Document, entry.Id, "Camera.EditLens", held => held with { Framing = Some(framing) }));
        return new View.Flex(PhysicalAxis.Vertical, [
            PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Framing"), selected, measures, static measure => Wording.Write(LocalText.Culture, Word(measure)),
                measure => measure.Of(camera).Map(value => Framed(new CameraFraming(measure, value))).IfNone(unitIO)),
            .. selected.Of(camera).ToSeq().Bind(value => Settings(workspace, PanelInterface.KeyOf(entry.Id), new CameraFraming(selected, value), [
                Property.Of(static (CameraFraming framing) => framing.Value) with {
                    Name = Wording.Write(LocalText.Culture, Word(selected)),
                    Domain = static framing => new Domain<double>.Measured(framing.Measure switch {
                        CameraMeasure.FieldOfView => Scale.Angle.Within(new Limit(0d) { Excluded = true }, new Limit(double.Pi) { Excluded = true }),
                        CameraMeasure.Extent { Unit: var unit } => Lengths(unit),
                        CameraMeasure.FocalLength => Lengths(LengthUnit.Millimeters),
                    }),
                },
            ], Framed)),
        ]) { Gap = Gap.Inner };

        static Scale Lengths(LengthUnit unit) => new Scale(new Notation.Number { Suffix = $" {unit.DisplaySymbol}" }).Above(new Limit(0d) { Excluded = true });

        static string Word(CameraMeasure measure) => measure switch {
            CameraMeasure.FieldOfView { Axis: CameraMeasureAxis.Horizontal } => "Camera.HorizontalAngle",
            CameraMeasure.FieldOfView { Axis: CameraMeasureAxis.Vertical } => "Camera.VerticalAngle",
            CameraMeasure.FieldOfView => "Camera.DiagonalAngle",
            CameraMeasure.Extent { Axis: CameraMeasureAxis.Horizontal } => "Camera.HorizontalExtent",
            CameraMeasure.Extent { Axis: CameraMeasureAxis.Vertical } => "Camera.VerticalExtent",
            CameraMeasure.Extent => "Camera.DiagonalExtent",
            CameraMeasure.FocalLength => "Camera.FocalLength",
        };
    }

    // --- [CUES]

    private static Seq<View> Cues(Workspace workspace, QueuedRender entry, AnimationKind.Keyframes keys) {
        RhinoDoc doc = workspace.Document;
        Seq<Guid> views = NamedViews(workspace);
        Lst<CameraCue> stops = toList(keys.Cues);
        int last = stops.Count - 1;
        Seq<ScheduledCue> schedule = CameraNavigation.Schedule(entry.Series);
        Seq<int> cuts = KeyPlanSnapshot.Cuts(workspace, entry.Id);
        return [.. keys.Cues.Map(CueRow), Inserted("Camera.AddView", stops.Count)];

        IO<Unit> Changed(Lst<CameraCue> next) => CameraMotion.Changed(workspace, entry, keys with { Cues = toSeq(next) });

        View Inserted(string key, int index) => PanelLayout.Button(Wording.Write(LocalText.Culture, key), views.Head.Map(first => CameraNavigation.Start(doc, key,
            CameraMotion.Answered(doc, PanelLayout.Choices(key, first, views, id => new Item<Guid>(NameOf(workspace, id)))).Bind(view => Changed(stops.Insert(index, new CameraCue(view))))))
            .ToFin(Wording.Reason(LocalText.Culture, "Refusal.Camera.NoView")));

        View CueRow(CameraCue cue, int index) {
            Option<ScheduledCue> held = schedule.At(index);
            string caption = held.Map(at => CueLabel(workspace, entry, at)).IfNone(() => NameOf(workspace, cue.View));
            Key key = PanelInterface.KeyOf(cue.Occurrence).Under(new Key.Named(nameof(Cues)).Under(PanelInterface.KeyOf(entry.Id)));
            IO<Unit> Apply(CameraCue next) => Changed(stops.SetItem(index, next));
            IO<Unit> Move(int to) => Changed(stops.SetItem(index, stops[to] with { Station = cue.Station }).SetItem(to, cue with { Station = stops[to].Station }));
            return new View.Opening(new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 },
                new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, [
                    PanelLayout.Button(Wording.Write(LocalText.Culture, "Views.Stand"), held.Map(_ => CameraNavigation.Seek(doc, entry, cue.Occurrence)).ToFin(Wording.Reason(LocalText.Culture, "Refusal.Camera.NoFrame")),
                        held.Map(at => CueLabel(workspace, entry, at, "Camera.VisitCue"))),
                    .. held.Filter(at => cuts.Exists(cut => cut == at.Frame)).Map(at => Button("Camera.BeforeCut", CameraNavigation.Seek(doc, entry, at.Frame - 1))).ToSeq(),
                    PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.ReplaceView"), cue.View, views, id => NameOf(workspace, id), id => Apply(cue with { View = id })),
                    .. Conversions.Present(index < last, PanelLayout.Setting(Wording.Write(LocalText.Culture, "Camera.Departure"), cue.Departure, s_paces.Map(static row => row.Pace),
                        static pace => Wording.Write(LocalText.Culture, s_paces.Find(row => row.Pace == pace).Map(static row => row.Key).IfNone("Camera.PaceLinear")),
                        pace => Apply(cue with { Departure = pace }))).ToSeq(),
                    .. held.Filter(static at => at.Between.First < at.Between.Last).ToSeq().Bind(at => entry.Series.ToSeq().Bind(series => Settings(workspace, key, at, [
                        Row.Of<ScheduledCue, double>("Cue Time", placed => Some(placed.Frame / series.Rate),
                            (placed, seconds) => placed with { Frame = int.CreateChecked(double.Round(seconds * series.Rate, MidpointRounding.AwayFromZero)) },
                            placed => new Domain<double>.Measured(new Scale(s_cueTime).Within(placed.Between.First / series.Rate, placed.Between.Last / series.Rate))).Member,
                    ], next => CameraMotion.Placed(workspace, entry, keys, next)))),
                    .. cue.Station.Map(_ => Button("Camera.CueAutoTime", Apply(cue with { Station = None }))).ToSeq(),
                    new View.Flex(PhysicalAxis.Horizontal, [
                        .. index > 0 ? Seq(Button("Camera.MoveEarlier", Move(index - 1))) : [],
                        .. index < last ? Seq(Button("Camera.MoveLater", Move(index + 1))) : [],
                        Inserted("Camera.AddCueAfter", index + 1),
                        .. Conversions.Present(stops.Count > 2, Button("Camera.RemovePoint", Changed(stops.RemoveAt(index)))).ToSeq(),
                    ]) { Gap = Gap.Inner },
                ]) { Gap = Gap.Inner })) {
                Key = key,
                Accessibility = new() { Role = AccessibilityRole.PopUpButton, Label = caption },
            };
        }
    }

    // --- [PATHS]

    private static View PathSection(Workspace workspace, QueuedRender entry, AnimationSeries series, MotionPath path) {
        RhinoDoc doc = workspace.Document;
        CameraPath drawn = path.Drawn();
        string title = path.Target ? "Camera.TargetPath" : "Camera.EyePath";
        bool planned = workspace.View.PlanPath == Some((entry.Id, path.Target));
        IO<Unit> show = CameraNavigation.Stop(doc) >> Workspace.Write(doc, view => view with { Entry = Some(entry.Id), ShowViewport = true });
        return PanelLayout.Section(Wording.Write(LocalText.Culture, title), [
            PanelLayout.Note(drawn switch {
                CameraPath.FromPoints { Points.Count: 1 } => Wording.Write(LocalText.Culture, "Camera.FixedPoint"),
                CameraPath.FromPoints points => Wording.Write(LocalText.Culture, "Camera.PointCount", ("count", points.Vertices.Count)),
                CameraPath.FromCurve => Wording.Write(LocalText.Culture, "Camera.LinkedCurve"),
                CameraPath.FromSamples or CameraPath.AboveGround => Wording.Write(LocalText.Culture, "Camera.RecordedPath"),
            }),
            .. Moving(workspace, entry, series, CameraMotion.Settings(path, doc.ModelUnits)),
            new View.Flex(PhysicalAxis.Horizontal, [
                Started(doc, "Camera.ReplacePath", CameraMotion.Rail(doc, path.Target).Bind(next => CameraMotion.Changed(workspace, entry, path.Redrawn(next)))),
                .. Steps(workspace, entry, path, CameraMotion.PathSteps),
                .. Conversions.Present(drawn is not CameraPath.FromPoints { Points.Count: 1 }, Started(doc, path.Path is CameraPath.AboveGround ? "Camera.ChangeGround" : "Camera.WalkOnGround",
                    CameraMotion.Walk(doc, path.Path).Bind(walk => CameraMotion.Changed(workspace, entry, path.Replaced(walk))))).ToSeq(),
                .. drawn switch {
                    CameraPath.FromPoints points => [
                        Button("Camera.EditOnModel", show),
                        .. Conversions.Present(points.Points.Count > 1, Button(planned ? "Camera.EndPlanEdit" : "Camera.EditOnPlan",
                            Workspace.Write(doc, view => view with { PlanPath = Conversions.Present(!planned, (entry.Id, path.Target)) }))).ToSeq(),
                    ],
                    CameraPath.FromCurve curve => Seq(Started(doc, "Camera.EditLinkedCurve", show >> CameraMotion.EditGrips(doc, curve))),
                    CameraPath.FromSamples or CameraPath.AboveGround => [],
                },
            ]) { Gap = Gap.Inner },
            .. drawn is CameraPath.FromPoints { Points.Count: > 1 } edited ? Seq<View>(Points(workspace, entry, path, edited)) : [],
        ]) with { Key = new Key.Named(title).Under(PanelInterface.KeyOf(entry.Id)) };
    }

    private static View.Opening Points(Workspace workspace, QueuedRender entry, MotionPath path, CameraPath.FromPoints drawn) {
        RhinoDoc doc = workspace.Document;
        CameraPath.FromPoints rail = drawn with { Points = drawn.Vertices, Closed = drawn.IsClosed };
        Lst<Point3d> points = toList(rail.Points);
        return new View.Opening(new View.Text(Wording.Write(LocalText.Culture, "Camera.EditPoints")) { Role = TypeRole.Label },
            new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, rail.Points.Map<View>((point, index) => new View.Flex(PhysicalAxis.Horizontal, [
                PanelLayout.Note(Wording.Write(LocalText.Culture, "Camera.Point", ("index", index + 1))).Stretched(PhysicalAxis.Horizontal),
                Placing("Camera.MovePoint", point, index, rail),
                .. Conversions.Present(rail.Closed || index < points.Count - 1, Placing("Camera.InsertPoint", point, index + 1, rail with { Points = toSeq(points.Insert(index + 1, point)) })).ToSeq(),
                .. Conversions.Present(points.Count > (rail.Closed ? 3 : 2), Started(doc, "Camera.RemovePoint",
                    CameraMotion.Changed(workspace, entry, path.Redrawn(rail with { Points = toSeq(points.RemoveAt(index)) })))).ToSeq(),
            ]) { Gap = Gap.Inner })) { Gap = Gap.Inner })) {
            Key = new Key.Named(nameof(Points)).Under(new Key.Named(path.Target ? "Camera.TargetPath" : "Camera.EyePath").Under(PanelInterface.KeyOf(entry.Id))),
            Style = StyleRole.Button,
        };

        View Placing(string key, Point3d from, int at, CameraPath.FromPoints proposed) {
            Fin<CameraPath.FromPoints> Moved(Point3d position) => proposed.Moved(at, position, doc.ModelAbsoluteTolerance);
            return Started(doc, key, CameraMotion.Picking(doc, CameraMotion.Point(doc, "Camera.PlacePoint", new PointRequest { Base = Some(from) }
                    .Previewed(move => CameraGuides.RailGuide(Moved(move.At).IfFail(proposed), at, path.Target))))
                .Bind(position => IO.lift(() => Moved(position)).OnMainThread).Bind(next => CameraMotion.Changed(workspace, entry, path.Redrawn(next))));
        }
    }
}
