using System.Drawing;
using NodaTime;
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

public closed record RenderControl {
    public sealed record Pause(bool Paused) : RenderControl;
    public sealed record Lock(bool Locked) : RenderControl;
    public sealed record Effects(bool Shown) : RenderControl;
    public sealed record Limit(Option<int> Passes) : RenderControl;
}

public sealed record RenderProgress(Size Size, Instant Started, int Pass, Option<int> Limit, bool ForCapture = false) {
    public Option<uint> Frame { get; init; }
    public Option<string> Status { get; init; }
    public Option<Instant> PausedAt { get; init; }
    public Option<double> Done { get; init; }
    public bool Locked { get; init; }
    public bool Effects { get; init; } = true;
    public bool Converged { get; init; }
    public bool Failed { get; init; }

    internal double Portion { get; init; }
    internal int Restarts { get; init; }

    public bool Completed => Failed || (!Locked && Frame.IsSome && Pass > 0 && (Converged || Limit.Map(limit => Pass >= limit).IfNone(ForCapture)));

    public Option<double> Share
        => Converged ? Some(1d) : Done || Limit.Map(limit => limit switch { > 0 => double.Clamp((Pass + Portion) / limit, 0d, 1d), _ => 1d });

    internal bool Rests => Locked || PausedAt.IsSome || Completed || Size is not { Width: > 0, Height: > 0 };

    public RenderProgress With(RenderControl control, Instant now)
        => control switch {
            RenderControl.Pause { Paused: false } => PausedAt.Map(at => this with { Started = Started + (now - at), PausedAt = None }).IfNone(this),
            RenderControl.Pause => this with { PausedAt = PausedAt | Some(now) },
            RenderControl.Lock { Locked: var locked } => this with { Locked = locked },
            RenderControl.Effects { Shown: var shown } => this with { Effects = shown },
            RenderControl.Limit { Passes: var passes } => this with { Limit = passes.Filter(static limit => limit > 0) },
        };

    internal RenderProgress Changed(Instant now) => this with { Started = now, PausedAt = None, Pass = 0, Portion = 0d, Done = None, Converged = false };

    internal RenderProgress Restarted(Instant now) => Changed(now) with { Restarts = Restarts + 1 };

    internal RenderProgress Resized(Size size, Instant now) => Restarted(now) with { Size = size, Frame = None };

    internal RenderProgress Passed(PassOutcome outcome, uint frame)
        => this with {
            Pass = Pass + 1,
            Portion = 0d,
            Frame = Some(frame),
            Converged = outcome is PassOutcome.Converged,
            Done = outcome switch {
                PassOutcome.Converged => Some(1d),
                PassOutcome.Refined { Done: var done } => done,
            },
        };
}
