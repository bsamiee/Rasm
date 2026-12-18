using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rhino;

namespace Rasm.RhinoCommon.Viewport.Cameras;

public sealed class PlanProjection {
    private PlanProjection(CameraView camera) => Camera = camera;

    public CameraView Camera { get; }

    public Point2d Project(Point3d point) {
        Vector3d delta = point - Camera.Pose.Frame.Origin;
        return new((delta * Camera.Pose.Frame.XAxis - Camera.Window.Left) / Camera.Window.Width,
            (Camera.Window.Top - delta * Camera.Pose.Frame.YAxis) / Camera.Window.Height);
    }

    public Fin<(Seq<Point2d> Outline, Point2d Near, Point2d Far)> Project(CameraFrustum frustum) {
        Point2d near = Project(frustum.Near.Center);
        return frustum.Footprint(Camera.Pose.Frame with { Origin = frustum.Near.Center }).Map(outline =>
            (outline.Map(point => new Point2d(near.X + point.X / Camera.Window.Width, near.Y - point.Y / Camera.Window.Height)).Strict(),
                near, Project(frustum.Far.Center)));
    }

    public static Fin<PlanProjection> Fit(Plane orientation, BoundingBox bounds, Size pixels, LengthUnit units, double minimumSpan, double border)
        => from valid in Fault.Unless(orientation.IsValid && bounds.IsValid && pixels is { Width: > 0, Height: > 0 }
                && minimumSpan is > 0d and < double.PositiveInfinity && border is >= 1d and < double.PositiveInfinity,
                RhinoReason.Invalid, (orientation, bounds, pixels, minimumSpan, border))
           let basis = orientation with { Origin = bounds.Center }
           let local = new BoundingBox(bounds.GetCorners().Select(point => Coordinates(basis, point)))
           let extent = local.Diagonal
           let aspect = (double)pixels.Width / pixels.Height
           let height = border * double.Max(minimumSpan, double.Max(extent.Y, extent.X / aspect))
           let width = height * aspect
           let clearance = double.Max(width, height)
           let target = basis.PointAt(local.Center.X, local.Center.Y, local.Center.Z)
           let origin = basis.PointAt(local.Center.X, local.Center.Y, local.Max.Z + clearance)
           let window = new FrustumWindow(-width / 2d, width / 2d, -height / 2d, height / 2d, clearance / 2d, extent.Z + clearance * 2d)
           from finite in Fault.Unless(local.IsValid && origin.IsValid && target.IsValid && window.IsValid, RhinoReason.Invalid, bounds)
           let pose = new CameraPose(basis with { Origin = origin }, target, new CameraLens.Parallel(window.Radius))
           select new PlanProjection(new CameraView(pose, window, pixels, units));

    private static Point3d Coordinates(Plane plane, Point3d point) {
        Vector3d delta = point - plane.Origin;
        return new(delta * plane.XAxis, delta * plane.YAxis, delta * plane.ZAxis);
    }
}
