using Darkroom.Queue.Planning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino.DocObjects;
using Rhino.UI;

namespace Darkroom.Interface.Cameras;

internal static class CameraGuides {
    internal static Widget Frustum(CameraView camera)
        => camera.Frustum(new Interval(0d, camera.TargetDepth)).Map(static frustum =>
            new Widget(new WidgetPart(frustum.Edges.Map<Primitive>(static line => new Primitive.Path((ScalarPoint)line.From, (ScalarPoint)line.To))) {
                Role = WidgetRole.Guide,
                Style = new WidgetStyle { OccludedOpacity = 1d },
            })).IfFail(Widget.Empty);

    internal static Widget RailHandles(WidgetState<DarkroomState> state, QueuedRender entry, bool guides) {
        return Monoid.combine(Seq(false, true).Choose(target => EntryPath(entry, target).Map(path => Draw(path, target))));

        Widget Draw(AnimationPath.FromPoints path, bool target) {
            string title = DarkroomWords.Write(target ? "Camera.TargetPath" : "Camera.EyePath");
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

    internal static Option<(AnimationPath Path, Func<AnimationPath, AnimationKind> Replace)> RailAt(AnimationKind kind, bool target)
        => (kind, target) switch {
            (AnimationKind.Flythrough flight, false) => Some<(AnimationPath, Func<AnimationPath, AnimationKind>)>(
                (flight.Path, path => flight with { Path = path, RecordedTargets = None })),
            (AnimationKind.CameraAndTarget pair, false) => Some<(AnimationPath, Func<AnimationPath, AnimationKind>)>((pair.Camera, path => pair with { Camera = path })),
            (AnimationKind.CameraAndTarget pair, true) => Some<(AnimationPath, Func<AnimationPath, AnimationKind>)>((pair.Target, path => pair with { Target = path })),
            (AnimationKind.Flythrough, true) or (AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.Keyframes or AnimationKind.Sun, _) => None,
        };

    internal static Widget CueStations(DarkroomState room, QueuedRender entry, Seq<KeyPlanCue> cues) {
        Func<Guid, int, string> label = CameraMotion.CueLabels(room, entry);
        return new(cues.Map(cue => new WidgetPart(new Primitive.Grip(cue.Eye) { Marker = Some(GripUserInterfaceObjectShape.Square) }) {
            Role = room.View.CameraFrame.Exists(frame => frame.Entry == entry.Id && frame.Frame == cue.Frame) ? WidgetRole.Caught : WidgetRole.Tick,
            Input = new PartInput.Press(new StateEdit((_, _) => CameraNavigation.Seek(room.Document, entry, cue.Frame))) {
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
