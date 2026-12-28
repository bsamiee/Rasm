using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino.UI;

namespace Darkroom.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraGuides {

    // --- [PATHS]

    private static Option<(AnimationSeries Series, MotionPath Path, CameraPath.FromPoints Points)> Drawn(QueuedRender entry, bool target)
        => from series in entry.Series
           from path in series.Path(target)
           from points in Optional(path.Drawn() as CameraPath.FromPoints).Filter(static drawn => !drawn.Timed)
           select (series, path, points);

    private static Property<Workspace, Seq<Point3d>> Vertices(Guid entry, bool target) {
        string name = target ? "Camera.TargetPath" : "Camera.EyePath";
        return new(new Key.Named(name).Under(PanelInterface.KeyOf(entry)), Wording.Write(LocalText.Culture, name),
            workspace => workspace.Chosen.Filter(held => held.Id == entry).Bind(held => Drawn(held, target)).Map(static drawn => drawn.Points.Vertices)) {
            Write = Some<Func<Workspace, Seq<Point3d>, Fin<Workspace>>>((workspace, vertices) =>
                from held in workspace.Chosen.Filter(held => held.Id == entry && workspace.View.CameraPlayback.IsNone).ToFin(Fault.Of(FinishingReason.Missing, entry))
                from drawn in Drawn(held, target).ToFin(Fault.Of(FinishingReason.NoAnimation, entry))
                let points = drawn.Points with { Points = vertices, Closed = drawn.Points.IsClosed }
                from valid in CameraRail.Through(vertices, points.Smooth, points.Closed)
                select workspace with {
                    Queue = workspace.Queue.Replaced(held with { Series = Some(drawn.Series.With(drawn.Path.Redrawn(points))) }),
                    View = workspace.View with { Pinned = None },
                }),
        };
    }

    internal static Option<Bound<Seq<Point3d>>> Stations(Workspace workspace, Snapshot<Workspace> state)
        => from held in workspace.View.PlanPath
           from entry in workspace.Chosen.Filter(chosen => chosen.Id == held.Entry && workspace.View.CameraPlayback.IsNone)
           from drawn in Drawn(entry, held.Target)
           select Vertices(entry.Id, held.Target).In(state);

    internal static Widget RailHandles(WidgetState<Workspace> state, QueuedRender entry, bool guides)
        => Monoid.combine(Seq(a: false, b: true).Choose(target => Drawn(entry, target).Map(drawn =>
            CameraHandles.Rail(state.Of(Vertices(entry.Id, target)), drawn.Points.IsClosed, target, guides,
                static index => Wording.Write(LocalText.Culture, "Camera.Point", ("index", index + 1))))));

    internal static Widget CueStations(Workspace workspace, QueuedRender entry, Seq<KeyPlanCue> cues)
        => new(cues.Map(cue => new WidgetPart(new Primitive.Grip(cue.Eye) { Marker = Some(GripUserInterfaceObjectShape.Square) }) {
            Role = workspace.View.CameraFrame == Some((entry.Id, cue.Stop.Frame)) ? WidgetRole.Caught : WidgetRole.Tick,
            Input = new PartInput.Press(new StateEdit((_, _) => cue.Visit(workspace, entry, cues.Filter(peer => peer.Eye == cue.Eye)))) { Key = Some(cue.KeyIn(entry)) },
            Tooltip = CameraRows.CueLabel(workspace, entry, cue.Stop),
            Style = new WidgetStyle { Reveal = WidgetReveal.Always, PickboxRadius = 8d, OccludedOpacity = 0.7d },
        }));
}
