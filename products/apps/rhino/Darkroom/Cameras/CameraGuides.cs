using Darkroom.Queue;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino.DocObjects;
using Rhino.UI;

namespace Darkroom.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraGuides {
    internal static Widget Frustum(CameraView camera)
        => camera.Frustum(new Interval(0d, camera.TargetDepth)).Map(static frustum =>
            new Widget(new WidgetPart(frustum.Edges.Map<Primitive>(static line => new Primitive.Path((ScalarPoint)line.From, (ScalarPoint)line.To))) {
                Role = WidgetRole.Guide,
                Style = new WidgetStyle { OccludedOpacity = 1d },
            })).IfFail(Widget.Empty);

    internal static Widget RailHandles(WidgetState<Workspace> state, QueuedRender entry, bool guides) {
        Seq<bool> targets = [false, true];
        return Monoid.combine(targets.Choose(target => EntryPath(entry, target).Map(path => Draw(path, target))));

        Widget Draw(CameraPath.FromPoints path, bool target) {
            string title = Wording.Write(LocalText.Culture, target ? "Camera.TargetPath" : "Camera.EyePath");
            Key rail = new Key.Named(target ? "Camera.TargetPath" : "Camera.EyePath").Under(PanelInterface.KeyOf(entry.Id));
            Seq<Bound<Point3d>> points = path.Vertices.Map((_, index) => {
                string label = Wording.Write(LocalText.Culture, "Camera.Point", ("index", index + 1));
                return state.Of(new Property<Workspace, Point3d>(new Key.Ordinal((uint)index).Under(rail), $"{title} · {label}",
                    workspace => workspace.Chosen.Filter(held => held.Id == entry.Id).Bind(held => EntryPath(held, target)).Bind(held => held.Vertices.At(index))) {
                    Write = Some<Func<Workspace, Point3d, Fin<Workspace>>>((workspace, position) => Moved(workspace, entry.Id, target, index, position,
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
            }))) + (guides && points.Count > 1 ? new Widget(RailStroke(points.Map(static point => (ScalarPoint)point), target, path.IsClosed)) : Widget.Empty);
        }
    }

    private static Fin<Workspace> Moved(Workspace workspace, Guid entry, bool target, int index, Point3d position, double tolerance)
        => from selected in workspace.Chosen.Filter(held => held.Id == entry && workspace.View.CameraPlayback.IsNone)
               .ToFin(Fault.Of(FinishingReason.Missing, entry))
           from series in selected.Series.ToFin(Fault.Of(FinishingReason.NoAnimation, entry))
           from rail in RailAt(series.Sequence.Kind, target).ToFin(Fault.Of(RhinoReason.Missing, entry))
           from prior in Optional(rail.Path as CameraPath.FromPoints).ToFin(Fault.Of(RhinoReason.Mismatched, entry))
           from moved in prior.Moved(index, position, tolerance)
           select workspace with {
               Queue = workspace.Queue.Replaced(selected with { Series = Some(series with { Sequence = series.Sequence with { Kind = rail.Replace(moved) } }) }),
               View = workspace.View with { PinnedPrints = [], PinnedGrade = None },
           };

    private static Option<CameraPath.FromPoints> EntryPath(QueuedRender entry, bool target)
        => entry.Series.Bind(series => RailAt(series.Sequence.Kind, target)).Bind(static rail => Optional(rail.Path as CameraPath.FromPoints));

    internal static Option<(CameraPath Path, Func<CameraPath, AnimationKind> Replace)> RailAt(AnimationKind kind, bool target) {
        return ((kind, target) switch {
            (AnimationKind.Flythrough flight, false) => Some<(CameraPath Path, Func<CameraPath, AnimationKind> Replace)>(
                (flight.Path, path => flight with { Path = path, RecordedTargets = None })),
            (AnimationKind.CameraAndTarget pair, false) => Some<(CameraPath Path, Func<CameraPath, AnimationKind> Replace)>((pair.Camera, path => pair with { Camera = path })),
            (AnimationKind.CameraAndTarget pair, true) => Some<(CameraPath Path, Func<CameraPath, AnimationKind> Replace)>((pair.Target, path => pair with { Target = path })),
            (AnimationKind.Flythrough, true) or (AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.Keyframes or AnimationKind.Sun, _) => None,
        }).Map(Planned);

        static (CameraPath Path, Func<CameraPath, AnimationKind> Replace) Planned((CameraPath Path, Func<CameraPath, AnimationKind> Replace) rail)
            => rail.Path is CameraPath.AboveGround walk ? Planned((walk.Plan, plan => rail.Replace(walk with { Plan = plan }))) : rail;
    }

    internal static Widget CueStations(Workspace workspace, QueuedRender entry, Seq<KeyPlanCue> cues) {
        Func<Guid, int, string> label = CameraMotion.CueLabels(workspace, entry);
        return new(cues.Map(cue => new WidgetPart(new Primitive.Grip(cue.Eye) { Marker = Some(GripUserInterfaceObjectShape.Square) }) {
            Role = workspace.View.CameraFrame.Exists(frame => frame.Entry == entry.Id && frame.Frame == cue.Frame) ? WidgetRole.Caught : WidgetRole.Tick,
            Input = new PartInput.Press(new StateEdit((_, _) =>
                Visit(workspace, entry, cue, cues.Filter(peer => peer.Eye == cue.Eye), label))) {
                Key = Some(CueKey(entry, cue)),
            },
            Tooltip = label(cue.Cue.View, cue.Frame),
            Style = new WidgetStyle { Reveal = WidgetReveal.Always, PickboxRadius = 8d, OccludedOpacity = 0.7d },
        }));
    }

    internal static IO<Unit> Visit(Workspace workspace, QueuedRender entry, KeyPlanCue cue, Seq<KeyPlanCue> nearby,
        Func<Guid, int, string> label)
        => nearby.Count > 1
            ? ViewRows.Chosen(workspace, "Camera.ChooseCue", cue, nearby,
                choice => new Item<KeyPlanCue>(label(choice.Cue.View, choice.Frame)),
                choice => CameraNavigation.Seek(workspace.Document, entry, choice.Cue.Occurrence))
            : CameraNavigation.Seek(workspace.Document, entry, cue.Cue.Occurrence);

    internal static Key CueKey(QueuedRender entry, KeyPlanCue cue)
        => PanelInterface.KeyOf(cue.Cue.Occurrence).Under(new Key.Named(nameof(KeyPlanCue)).Under(PanelInterface.KeyOf(entry.Id)));

    internal static Widget Traces(Seq<PlanTrace> traces)
        => new(traces.Filter(static trace => trace.Points.Count > 1).Map(static trace => {
            bool closed = trace.Points.Count > 2 && trace.Points[0] == trace.Points[^1];
            return RailStroke(trace.Points.Take(trace.Points.Count - (closed ? 1 : 0)).Map(static point => (ScalarPoint)point), trace.Aim, closed);
        }));

    internal static Widget RailGuide(Seq<Point3d> points, int active, bool target) {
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
}
