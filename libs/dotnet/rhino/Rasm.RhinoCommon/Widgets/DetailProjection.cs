using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class DetailProjection {
    private readonly Func<Point3d, Option<Point2d>> _project;
    private readonly InsetCamera _camera;
    private readonly Option<Guid> _viewport;
    private readonly Option<Curve> _clip;

    private DetailProjection(Point3d focus, Func<Point3d, Option<Point2d>> project, double zoom, double pointsPerUnit,
        InsetCamera camera, Option<Guid> viewport, Option<Curve> clip)
        => (Focus, _project, Zoom, PointsPerUnit, _camera, _viewport, _clip) = (focus, project, zoom, pointsPerUnit, camera, viewport, clip);

    public Point3d Focus { get; }
    public double Zoom { get; }
    public double PointsPerUnit { get; }
    public DetailScale Scale => new(PointsPerUnit);

    public Primitive.Inset.Model Model(double radius)
        => new(Focus, _camera is InsetCamera.Planar ? PointsPerUnit : Zoom, radius) { Camera = _camera, Viewport = _viewport, Clip = _clip };

    public Option<Point2d> TryProject(Point3d point) => _project(point);

    public Point2d Project(Point3d point) => _project(point).IfNone(Point2d.Unset);

    // --- [PLANAR]

    public static Option<DetailProjection> At(Plane plane, Point3d focus, double pointsPerUnit)
        => plane.IsValid && focus.IsValid && pointsPerUnit is > 0d and < double.PositiveInfinity
            ? Planar(plane, focus, pointsPerUnit, None)
            : None;

    public static Option<DetailProjection> Fit(Plane plane, Point3d focus, Seq<Point3d> subject, double radius, Option<Curve> clip = default)
        => plane.IsValid && focus.IsValid
            ? subject.Traverse(point => point.IsValid ? Some(InPlane(plane, point - focus)) : None).As()
                .Bind(offsets => Fitted(offsets, radius, clip)).Filter(double.IsFinite)
                .Map(scale => Planar(plane, focus, scale, clip))
            : None;

    public static Option<(Func<Point2d, Point2d> Project, double Scale)> Fit(Seq<Point2d> subject, double radius, Option<Point2d> focus = default, Option<Curve> clip = default) {
        Seq<Point2d> points = subject.Strict();
        return !points.IsEmpty && points.ForAll(static point => point.IsValid) && focus.ForAll(static point => point.IsValid) ? Placed() : None;

        Option<(Func<Point2d, Point2d> Project, double Scale)> Placed() {
            Point2d center = focus.IfNone(() => {
                Box2d bounds = Box2d.Spanning(points.Map(static point => new Vector2d(point.X, point.Y)));
                return new(double.Lerp(bounds.X.T0, bounds.X.T1, 0.5d), double.Lerp(bounds.Y.T0, bounds.Y.T1, 0.5d));
            });
            return Fitted(points.Map(point => point - center), radius, clip).Filter(double.IsFinite)
                .Map<(Func<Point2d, Point2d> Project, double Scale)>(scale => (point => point.IsValid ? new((point - center) * scale) : Point2d.Unset, scale));
        }
    }

    private static Vector2d InPlane(Plane plane, Vector3d offset) => new(offset * plane.XAxis, offset * plane.YAxis);

    private static DetailProjection Planar(Plane plane, Point3d focus, double scale, Option<Curve> clip)
        => new(focus, point => point.IsValid ? Some(new Point2d(InPlane(plane, point - focus) * scale)) : None, 1d, scale, new InsetCamera.Planar(plane), None, clip);

    // --- [LIVE]

    public static Option<DetailProjection> At(RhinoViewport viewport, Point3d focus, double zoom, Option<Point3d> calibration = default)
        => zoom is > 0d and < double.PositiveInfinity
            ? Screen(viewport, focus, calibration).Map(held => Magnified(viewport.Id, held, focus, zoom, None))
            : None;

    public static Option<DetailProjection> Fit(RhinoViewport viewport, Point3d focus, Seq<Point3d> subject, double radius, Interval zoom,
        Option<Point3d> calibration = default, Option<Curve> clip = default)
        => zoom is { T0: > 0d, T1: < double.PositiveInfinity } && zoom.T0 <= zoom.T1
            ? from held in Screen(viewport, focus, calibration)
              from offsets in subject.Traverse(point => ScreenOffset(held.Matrix, held.Center, point)).As()
              from scale in Fitted(offsets, radius * held.Dpi, clip)
              select Magnified(viewport.Id, held, focus, double.Clamp(scale, zoom.T0, zoom.T1), clip)
            : None;

    private static DetailProjection Magnified(Guid viewport, (Transform Matrix, Point2d Center, double Dpi, double Pixels) screen, Point3d focus, double zoom, Option<Curve> clip) {
        double scale = zoom / screen.Dpi;
        return new(focus, point => ScreenOffset(screen.Matrix, screen.Center, point).Map(offset => new Point2d(offset * scale)), zoom, screen.Pixels * scale,
            new InsetCamera.Live(), Optional(viewport).Filter(static id => id != Guid.Empty), clip);
    }

    private static Option<Vector2d> ScreenOffset(Transform matrix, Point2d focus, Point3d point)
        => ClientPoint(matrix, point).Map(at => new Vector2d(at.X - focus.X, focus.Y - at.Y));

    private static Option<(Transform Matrix, Point2d Center, double Dpi, double Pixels)> Screen(RhinoViewport viewport, Point3d focus, Option<Point3d> calibration) {
        double dpi = Optional(viewport.ParentView).Bind(static view => Optional(view.DisplayPipeline)).Map<double>(static pipeline => pipeline.DpiScale).IfNone(1d);
        return dpi is > 0d and < double.PositiveInfinity
            ? from matrix in ScreenTransform(viewport)
              from center in ClientPoint(matrix, focus)
              from pixels in CalibrationScale(viewport, matrix, calibration.IfNone(focus))
              select (matrix, center, dpi, pixels)
            : None;
    }

    private static Option<double> CalibrationScale(RhinoViewport viewport, Transform matrix, Point3d point)
        => ClientPoint(matrix, point).IsSome && viewport.GetWorldToScreenScale(point, out double pixels) && pixels is > 0d and < double.PositiveInfinity
            ? Some(pixels)
            : None;

    // --- [SCREEN]

    internal static Option<Transform> ScreenTransform(RhinoViewport viewport)
        => viewport is { IsValidCamera: true, IsValidFrustum: true }
            && viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Screen) is { IsIdentity: false, IsValid: true } matrix
            ? Some(matrix)
            : None;

    internal static Option<Point2d> ClientPoint(Transform matrix, Point3d point) {
        double w = HomogeneousW(matrix, point);
        return point.IsValid && w is > 0d and < double.PositiveInfinity && matrix * point is { IsValid: true } screen
            ? Some(new Point2d(screen.X, screen.Y))
            : None;
    }

    internal static Option<(Point2d From, Point2d To)> Segment(Transform matrix, Point3d from, Point3d to) {
        double w0 = HomogeneousW(matrix, from);
        double w1 = HomogeneousW(matrix, to);
        return from.IsValid && to.IsValid && double.IsFinite(w0) && double.IsFinite(w1)
            ? (w0 > 0d, w1 > 0d) switch {
                (true, true) => Pair(from, to),
                (true, false) => Pair(from, Clipped(from, to, w0, w1)),
                (false, true) => Pair(Clipped(from, to, w0, w1), to),
                (false, false) => None,
            }
            : None;

        Option<(Point2d From, Point2d To)> Pair(Point3d start, Point3d end)
            => from a in ClientPoint(matrix, start)
               from b in ClientPoint(matrix, end)
               select (a, b);

        static Point3d Clipped(Point3d start, Point3d end, double startW, double endW)
            => start + (end - start) * ((1e-3d * double.Max(startW, endW) - startW) / (endW - startW));
    }

    private static double HomogeneousW(Transform matrix, Point3d point)
        => matrix.M30 * point.X + matrix.M31 * point.Y + matrix.M32 * point.Z + matrix.M33;

    private static Option<double> Fitted(Seq<Vector2d> subject, double radius, Option<Curve> clip) {
        Seq<Vector2d> points = subject.Strict();
        return !points.IsEmpty && points.ForAll(static point => point.IsValid) && radius is > 0d and < double.PositiveInfinity
            ? clip.Traverse(curve => LensOutline.Of(curve, radius)).As()
                .Map(outline => points.Filter(static point => point.Length > 0d)
                    .Map(point => outline.Map(held => radius * held.Reach(point / point.Length)).IfNone(radius) / point.Length)
                    .Min(double.PositiveInfinity))
                .Filter(static scale => scale > 0d)
            : None;
    }
}
