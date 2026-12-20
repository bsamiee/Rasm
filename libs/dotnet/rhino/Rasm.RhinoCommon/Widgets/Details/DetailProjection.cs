using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino.Display;
using Rhino.Geometry.Intersect;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Details;

public sealed class DetailProjection {
    private readonly Func<Point3d, Option<Vector2d>> _offset;
    private readonly InsetCamera _camera;
    private readonly Option<Guid> _viewport;
    private readonly Option<Curve> _clip;

    private DetailProjection(Point3d focus, double zoom, double pointsPerUnit, Func<Point3d, Option<Vector2d>> offset,
        InsetCamera camera, Option<Guid> viewport, Option<Curve> clip)
        => (Focus, Zoom, PointsPerUnit, _offset, _camera, _viewport, _clip) = (focus, zoom, pointsPerUnit, offset, camera, viewport, clip);

    public Point3d Focus { get; }
    public double Zoom { get; }
    public double PointsPerUnit { get; }
    public DetailScale Scale => new(PointsPerUnit);

    public Primitive.Inset.Model Model(double radius)
        => new(Focus, _camera is InsetCamera.Planar ? PointsPerUnit : Zoom, radius) { Camera = _camera, Viewport = _viewport, Clip = _clip };

    public Option<Point2d> TryProject(Point3d point)
        => _offset(point).Map(offset => new Point2d(offset * (_camera is InsetCamera.Planar ? PointsPerUnit : Zoom))).Filter(static point => point.IsValid);

    public Point2d Project(Point3d point) => TryProject(point).IfNone(Point2d.Unset);

    public static Option<DetailProjection> At(Plane plane, Point3d focus, double pointsPerUnit)
        => Conversions.Present(plane.IsValid && focus.IsValid && double.IsFinite(pointsPerUnit) && pointsPerUnit > 0d, Planar(plane, focus, pointsPerUnit, None));

    public static Option<DetailProjection> Fit(Plane plane, Point3d focus, Seq<Point3d> subject, double radius, Option<Curve> clip = default)
        => plane.IsValid && focus.IsValid
            ? from offsets in subject.Traverse(point => PlanarOffset(plane, focus, point)).As()
              from scale in Fitted(offsets, radius, clip).Filter(double.IsFinite)
              select Planar(plane, focus, scale, clip)
            : None;

    public static Option<(Func<Point2d, Point2d> Project, double Scale)> Fit(Seq<Point2d> subject, double radius, Option<Point2d> focus = default, Option<Curve> clip = default) {
        Seq<Point2d> points = subject.Strict();
        return !points.IsEmpty && points.ForAll(static point => point.IsValid) && focus.ForAll(static point => point.IsValid) ? Placed() : None;

        Option<(Func<Point2d, Point2d> Project, double Scale)> Placed() {
            Point2d center = focus.IfNone(() => {
                Box2d bounds = Box2d.Spanning(points.Map(static point => new Vector2d(point.X, point.Y)));
                return new Point2d(double.Lerp(bounds.X.T0, bounds.X.T1, 0.5d), double.Lerp(bounds.Y.T0, bounds.Y.T1, 0.5d));
            });
            return Fitted(points.Map(point => point - center), radius, clip).Filter(double.IsFinite)
                .Map<(Func<Point2d, Point2d> Project, double Scale)>(scale => (point => point.IsValid ? new((point - center) * scale) : Point2d.Unset, scale));
        }
    }

    private static Option<Vector2d> PlanarOffset(Plane plane, Point3d focus, Point3d point) {
        Vector3d vector = point - focus;
        return Conversions.Present(point.IsValid, new Vector2d(vector * plane.XAxis, vector * plane.YAxis));
    }

    private static DetailProjection Planar(Plane plane, Point3d focus, double scale, Option<Curve> clip)
        => new(focus, 1d, scale, point => PlanarOffset(plane, focus, point), new InsetCamera.Planar(plane), None, clip);

    public static Option<DetailProjection> At(RhinoViewport viewport, Point3d focus, double zoom, Option<Point3d> calibration = default)
        => zoom is > 0d and < double.PositiveInfinity ? Live(viewport, focus, calibration, _ => Some(zoom), None) : None;

    public static Option<DetailProjection> Fit(RhinoViewport viewport, Point3d focus, Seq<Point3d> subject, double radius, Interval zoom,
        Option<Point3d> calibration = default, Option<Curve> clip = default)
        => zoom is { T0: > 0d, T1: < double.PositiveInfinity } && zoom.T0 <= zoom.T1
            ? Live(viewport, focus, calibration, screen => subject.Traverse(screen.Project).As()
                .Bind(offsets => Fitted(offsets, radius, clip, screen.Dpi)).Map(scale => double.Clamp(scale, zoom.T0, zoom.T1)), clip)
            : None;

    private static Option<DetailProjection> Live(RhinoViewport viewport, Point3d focus, Option<Point3d> calibration,
        Func<DetailViewport, Option<double>> fit, Option<Curve> clip)
        => from screen in DetailViewport.Of(viewport, focus)
           let sample = calibration.IfNone(focus)
           where screen.Project(sample).IsSome
           from scale in fit(screen)
           from pixels in viewport.GetWorldToScreenScale(sample, out double pixelsPerUnit) && pixelsPerUnit is > 0d and < double.PositiveInfinity
               ? Some(pixelsPerUnit) : None
           select new DetailProjection(focus, scale, pixels * scale / screen.Dpi, screen.Project, new InsetCamera.Live(),
               Conversions.Present(viewport.Id != Guid.Empty, viewport.Id), clip);

    private static Option<double> Fitted(Seq<Vector2d> points, double radius, Option<Curve> clip, double dpi = 1d)
        => !points.IsEmpty && points.ForAll(static point => point.IsValid) && radius is > 0d and < double.PositiveInfinity
            ? clip.Traverse(curve => LensOutline.Of(curve, radius * dpi)).As().Map(outline => points
                .Map(static point => (Point: point, Length: point.Length)).Filter(static held => held.Length > 0d)
                .Map(held => radius * outline.Map(shape => shape.Reach(held.Point / held.Length)).IfNone(1d) / held.Length)
                .Min(double.PositiveInfinity)).Filter(static scale => scale > 0d)
            : None;
}

internal readonly record struct DetailViewport(Transform Matrix, Point2d Screen, Point2d Client, double Dpi) {
    internal static Option<DetailViewport> Of(RhinoViewport viewport, Point3d focus)
        => Of(viewport, focus, viewport.ParentView?.DisplayPipeline?.DpiScale ?? 1d);

    internal static Option<DetailViewport> Of(RhinoViewport viewport, Point3d focus, double dpi)
        => from matrix in Viewports.ScreenTransform(viewport)
           where dpi is > 0d and < double.PositiveInfinity
           from screen in Viewports.ClientPoint(matrix, focus)
           let client = viewport.WorldToClient(focus)
           where client.IsValid
           select new DetailViewport(matrix, screen, client, dpi);

    internal Vector2d Local(Point2d client) => Relative(Client, client, Dpi);

    internal Option<Vector2d> Project(Point3d point) {
        DetailViewport view = this;
        return Viewports.ClientPoint(Matrix, point).Map(projected => Relative(view.Screen, projected, view.Dpi));
    }

    internal Seq<(Vector2d From, Vector2d To)> Contour(Seq<Point3d> outline) {
        DetailViewport view = this;
        Seq<(Vector2d From, Vector2d To)> edges = outline.Zip(outline.Tail).Choose(span => view.Segment(span.First, span.Second)).Strict();
        return edges.IsEmpty
            ? view.LonePoint(outline).Map(static at => (From: at, To: at)).ToSeq()
            : edges;
    }

    private Option<Vector2d> LonePoint(Seq<Point3d> outline)
        => outline.Choose(Project).Take(2).Strict() is [var point] ? Some(point) : None;

    internal Option<(Vector2d From, Vector2d To)> Segment(Point3d from, Point3d to) {
        DetailViewport view = this;
        Transform matrix = Matrix;
        (double first, double last) = (Viewports.W(matrix, from), Viewports.W(matrix, to));
        return from.IsValid && to.IsValid && double.IsFinite(first) && double.IsFinite(last) && double.Max(first, last) > 0d
            ? Project(first > 0d ? from : Clipped(from, to, first, last))
                .Bind(a => view.Project(last > 0d ? to : Clipped(to, from, last, first)).Map(b => (a, b)))
            : None;

        static Point3d Clipped(Point3d start, Point3d end, double outside, double inside)
            => start + (end - start) * ((1e-3d * inside - outside) / (inside - outside));
    }

    internal Box2d Local(SKRect rect) {
        Vector2d bottom = Local(new Point2d(rect.Left, rect.Bottom));
        Vector2d top = Local(new Point2d(rect.Right, rect.Top));
        return new Box2d(new Interval(bottom.X, top.X), new Interval(bottom.Y, top.Y));
    }

    internal SKRect ClientBounds(Box2d box)
        => new((float)(Client.X + box.X.T0 * Dpi), (float)(Client.Y - box.Y.T1 * Dpi),
            (float)(Client.X + box.X.T1 * Dpi), (float)(Client.Y - box.Y.T0 * Dpi));

    private static Vector2d Relative(Point2d origin, Point2d point, double dpi) => new((point.X - origin.X) / dpi, (origin.Y - point.Y) / dpi);

}

public static class ViewportProjection {
    extension(RhinoViewport viewport) {
        public Option<Transform> ToSheet(Rectangle3d sheet)
            => from screen in Viewports.ScreenTransform(viewport)
               let size = viewport.Size
               where sheet.IsValid && size is { Width: > 0, Height: > 0 }
               let corner = sheet.Plane with { Origin = sheet.Plane.PointAt(sheet.X.T0, sheet.Y.T1) }
               let projected = screen * Transform.PlaneToPlane(Plane.WorldXY, corner)
                   * Transform.Scale(Plane.WorldXY, sheet.Width, -sheet.Height, 1d)
               let planar = new Transform {
                   M00 = projected.M00, M01 = projected.M01, M03 = projected.M03,
                   M10 = projected.M10, M11 = projected.M11, M13 = projected.M13,
                   M22 = 1d,
                   M30 = projected.M30, M31 = projected.M31, M33 = projected.M33,
               }
               from inverse in planar.TryGetInverse(out Transform mapped) ? Some(mapped) : None
               select inverse * Transform.Scale(Plane.WorldXY, size.Width, size.Height, 1d);

        public Option<Point3d> Unproject(Point2d client, Plane plane)
            => Viewports.Sight(viewport, client).Bind(sight => Intersection.LinePlane(sight, plane, out double station) && station is >= 0d and <= 1d
                ? Conversions.Present(sight.PointAt(station)) : None);

        public Option<SKRect> ProjectBounds(Seq<Point3d> outline)
            => from first in outline.Head
               from center in viewport.GetFrustumCenter(out Point3d focus) ? Some(focus) : None
               from view in DetailViewport.Of(viewport, center, 1d)
               let bounds = Box2d.Spanning(view.Contour(outline.Add(first)).Bind(static span => Seq(span.From, span.To)))
               let box = view.ClientBounds(bounds)
               where box is { Width: >= 0f and < float.PositiveInfinity, Height: >= 0f and < float.PositiveInfinity }
               select box;
    }
}
