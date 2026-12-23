using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rhino.DocObjects;
using Rhino;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class PlanProjection {
    private readonly Transform _normalized;

    private PlanProjection(CameraView camera, Transform normalized) => (Camera, _normalized) = (camera, normalized);

    public CameraView Camera { get; }

    public Point2d Project(Point3d point) => new(_normalized * point);

    public Fin<(Seq<Point2d> Outline, Point2d Near, Point2d Far)> Project(CameraFrustum frustum)
        => frustum.Project(Project).Map(outline => (outline, Project(frustum.Near.Center), Project(frustum.Far.Center)));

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
