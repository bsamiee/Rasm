using System.Drawing;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Media;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlanCamera(Key Key, CameraView Camera, Vector2 Position, Vector2 Direction, Seq<Vector2> Field, GradientShape Fade);

public sealed class PlanProjection {
    private readonly Transform _normalized;

    private PlanProjection(CameraView camera, Transform normalized) => (Camera, _normalized) = (camera, normalized);

    public CameraView Camera { get; }

    public Point2d Project(Point3d point) => new(_normalized * point);

    public Fin<(Seq<Point2d> Outline, Point2d Near, Point2d Far)> Project(CameraFrustum frustum)
        => frustum.Project(Project).Map(outline => (outline, Project(frustum.Near.Center), Project(frustum.Far.Center)));

    public Fin<Point3d> Locate(Point2d normalized, Plane level)
        => from sight in Camera.Sight(normalized)
           from along in Fault.Unless(Intersection.LinePlane(sight, level, out double crossing), RhinoReason.Missing, (normalized, level)).Map(_ => crossing)
           select sight.PointAt(along);

    public Vector2 Place(Point3d point, Size extent) => Placed(Project(point), extent);

    public PlanCamera Place(Key key, CameraView camera, Size extent) {
        CameraView shown = camera.In(Camera.Unit);
        Vector2 position = Place(shown.Pose.Frame.Origin, extent);
        Vector2 direction = Place(shown.Pose.Target, extent) - position;
        return (from frustum in shown.Frustum(new Interval(0d, shown.TargetDepth))
                from field in Project(frustum)
                let outline = field.Outline.Map(corner => Placed(corner, extent)).Strict()
                select new PlanCamera(key, camera, position, direction, outline, Faded(outline, Placed(field.Near, extent), Placed(field.Far, extent))))
            .IfFail(_ => new PlanCamera(key, camera, position, direction, [], new GradientShape.Radial(UnitPoint.Center)));
    }

    private static Vector2 Placed(Point2d normalized, Size extent) => new((float)(normalized.X * extent.Width), (float)(normalized.Y * extent.Height));

    private static GradientShape Faded(Seq<Vector2> outline, Vector2 near, Vector2 far) {
        Vector2 low = new(outline.Min(static at => at.X), outline.Min(static at => at.Y));
        Vector2 high = new(outline.Max(static at => at.X), outline.Max(static at => at.Y));
        Vector2 size = high - low;
        UnitPoint from = Within(near);
        UnitPoint to = Within(far);
        return outline.Count < 3 || from == to || Vector2.DistanceSquared(near, far) < 1f
            ? new GradientShape.Radial(from) : new GradientShape.Axial(new UnitLine(from, to));

        UnitPoint Within(Vector2 at) => UnitPoint.Clamped(new(size.X is > 0f ? (at.X - low.X) / size.X : 0.5f, size.Y is > 0f ? (at.Y - low.Y) / size.Y : 0.5f));
    }

    public static Fin<PlanProjection> Fit(Plane orientation, BoundingBox bounds, Size pixels, LengthUnit units, double minimumSpan, double border)
        => from valid in Fault.Unless(orientation.IsValid && bounds.IsValid && pixels is { Width: > 0, Height: > 0 }
                && minimumSpan is > 0d and < double.PositiveInfinity && border is >= 1d and < double.PositiveInfinity,
                RhinoReason.Invalid, (orientation, bounds, pixels, minimumSpan, border))
           let basis = orientation with { Origin = bounds.Center }
           let local = new Box(basis, bounds.GetCorners())
           let aspect = (double)pixels.Width / pixels.Height
           let height = border * double.Max(minimumSpan, double.Max(local.Y.Length, local.X.Length / aspect))
           let width = height * aspect
           let clearance = double.Max(width, height)
           let origin = local.PointAt(0.5d, 0.5d, 1d) + clearance * basis.ZAxis
           let window = new FrustumWindow(-width / 2d, width / 2d, -height / 2d, height / 2d, clearance / 2d, local.Z.Length + clearance * 2d)
           from finite in Fault.Unless(local.IsValid && origin.IsValid && window.IsValid, RhinoReason.Invalid, bounds)
           let pose = new CameraPose(basis with { Origin = origin }, local.Center, new CameraLens.Parallel(window.Radius))
           let camera = new CameraView(pose, window, pixels, units)
           from normalized in camera.Map(CoordinateSystem.World, CoordinateSystem.Screen, normalizeScreen: true)
           select new PlanProjection(camera, normalized);
}
