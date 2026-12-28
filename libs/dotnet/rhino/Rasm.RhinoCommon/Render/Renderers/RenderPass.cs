using System.Drawing;
using Rasm.RhinoCommon.Viewport.Cameras;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RenderPass(int Number, Rectangle Area, CameraView Camera) {
    public Option<CameraView> Previous { get; init; }
    public SceneChanges Changes { get; init; } = SceneChanges.None;
    public HashMap<uint, InstanceMotion> Motions { get; init; }

    public bool Opens => Area.Location == System.Drawing.Point.Empty;

    public bool Closes => Area.Right == Camera.Pixels.Width && Area.Bottom == Camera.Pixels.Height;

    internal RenderPass In(Rectangle area) => (this with { Area = area }) switch {
        { Opens: true } opening => opening,
        var following => following with { Changes = SceneChanges.None, Motions = [] },
    };

    internal static Seq<Rectangle> Areas(Size size, Option<Size> largest) {
        Rectangle frame = new(System.Drawing.Point.Empty, size);
        return largest.Map(area => toSeq(from top in Enumerable.Sequence(0, size.Height - 1, area.Height)
                                         from left in Enumerable.Sequence(0, size.Width - 1, area.Width)
                                         select Rectangle.Intersect(frame, new Rectangle(new System.Drawing.Point(left, top), area))).Strict())
            .IfNone(Seq(frame));
    }
}

public closed record PassOutcome {
    public sealed record Refined(Option<double> Done = default) : PassOutcome;
    public sealed record Converged : PassOutcome;
}

internal sealed record PassState(CameraView Camera, uint Frame) {
    internal Option<SceneMotion> Scene { get; init; }
    internal Option<CameraView> Previous { get; init; }
    internal SceneChanges Changes { get; init; } = SceneChanges.None;
    internal int Restarts { get; init; }

    internal static bool Overlap(CameraView before, CameraView now) {
        return before.Unit == now.Unit && (before.Pose.Lens is CameraLens.Parallel) == (now.Pose.Lens is CameraLens.Parallel)
            && before.Pose.Frame.ZAxis * now.Pose.Frame.ZAxis > double.Cos(double.Pi / 4d)
            && Seq(now.Window.Near, now.TargetDepth, now.Window.Far).Exists(depth => {
                Rectangle3d sheet = now.SheetAt(depth);
                return Seq(0, 1, 2, 3).Map(sheet.Corner).Add(sheet.Center).Exists(Seen);
            });

        bool Seen(Point3d point) {
            Vector3d sight = point - before.Pose.Frame.Origin;
            double depth = -(sight * before.Pose.Frame.ZAxis);
            Rectangle3d sheet = before.SheetAt(depth);
            return (depth > 0d || before.Pose.Lens is CameraLens.Parallel)
                && sheet.X.IncludesParameter(sight * before.Pose.Frame.XAxis) && sheet.Y.IncludesParameter(sight * before.Pose.Frame.YAxis);
        }
    }

    internal PassState After(SceneChanges changes, CameraView camera, RenderProgress progress, Func<CameraView, CameraView, bool> keeps)
        => this with {
            Scene = Some(Scene.Match(Some: motion => motion.After(changes), None: () => SceneMotion.Of(changes))),
            Camera = camera,
            Frame = changes.Frame.IfNone(Frame),
            Previous = Previous.Filter(previous => progress.Restarts == Restarts && !changes.Relights && previous.Pixels == camera.Pixels && keeps(previous, camera)),
            Changes = changes,
            Restarts = progress.Restarts,
        };

    internal RenderPass Pass(int number)
        => new(number, new Rectangle(System.Drawing.Point.Empty, Camera.Pixels), Camera) {
            Previous = Previous,
            Changes = Changes,
            Motions = Scene.Map(static motion => motion.Motions).IfNone(HashMap<uint, InstanceMotion>()),
        };

    internal PassState Drawn => this with { Scene = Scene.Map(static motion => motion.Drawn), Previous = Some(Camera), Changes = SceneChanges.None };
}
