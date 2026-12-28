using System.ComponentModel;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino.Display;
using Rhino.Geometry.Intersect;
using SkiaSharp;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets.Callouts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class CalloutProjection {
    private readonly Plane _frame;
    private readonly Option<(CalloutViewport View, Point2d Origin)> _live;
    private readonly Option<Curve> _clip;

    private CalloutProjection(Plane frame, double pointsPerUnit, Option<Curve> clip, Point3d calibration, double zoom = 1d,
        Option<(CalloutViewport View, Point2d Origin)> live = default)
        => (_frame, PointsPerUnit, _clip, Calibration, Zoom, _live) = (frame, pointsPerUnit, clip, calibration, zoom, live);

    public Point3d Focus => _frame.Origin;
    public Point3d Calibration { get; }
    public bool IsPerspective => _live.Exists(static source => source.View.IsPerspective);
    public double Zoom { get; }
    public double PointsPerUnit { get; }
    public CalloutScale Scale => new(PointsPerUnit);

    public Primitive.Inset.Model Model(double radius)
        => _live.Match(
            Some: source => new Primitive.Inset.Model(Focus, Zoom, radius) { Viewport = Some(source.View.Id), Clip = _clip },
            None: () => new Primitive.Inset.Model(Focus, PointsPerUnit, radius) { Camera = InsetCamera.Planar(_frame), Clip = _clip });

    public Option<Point2d> TryProject(Point3d point)
        => _live.Match(
            Some: source => source.View.ProjectVisible(point).Map(at => new Point2d(source.View.Local(source.Origin, at) * Zoom)),
            None: () => PlanarOffset(_frame, point).Map(offset => new Point2d(offset * PointsPerUnit))).Filter(static at => at.IsValid);

    public Point2d Project(Point3d point) => TryProject(point).IfNone(Point2d.Unset);

    public Option<(Point2d From, Point2d To)> Project(Line edge)
        => _live.Match(
            Some: source => source.View.Segment(edge).Map(span =>
                (From: new Point2d(source.View.Local(source.Origin, span.From) * Zoom), To: new Point2d(source.View.Local(source.Origin, span.To) * Zoom))),
            None: () => from start in TryProject(edge.From)
                        from end in TryProject(edge.To)
                        select (From: start, To: end)).Filter(static span => span.From.IsValid && span.To.IsValid);

    public Seq<Seq<Point2d>> Paths(Seq<Point3d> points, bool closed = false) {
        Seq<Point3d> outline = closed && !points.IsEmpty && points[0] != points[^1] ? points.Add(points[0]) : points;
        Seq<(Point2d From, Point2d To)> edges = outline.Zip(outline.Skip(1)).Choose(pair => Project(new Line(pair.First, pair.Second)))
            .Filter(static span => span.From != span.To);
        Seq<Seq<Point2d>> runs = toSeq(edges.Segment(static (current, previous, _) => current.From != previous.To))
            .Map(static run => run[0].From.Cons(toSeq(run).Map(static span => span.To)).Strict()).Strict();
        return runs.Count > 1 && outline[0] == outline[^1] && runs[^1][^1] == runs[0][0]
            ? (runs[^1] + runs[0].Tail).Cons(runs.Skip(1).Take(runs.Count - 2)) : runs;
    }

    public Seq<Seq<Point2d>> Paths(Curve curve, Tolerances tolerances) {
        double pixels = PointsPerUnit * _live.Map(static source => source.View.Dpi).IfNone(1d);
        using PolylineCurve? sampled = curve.TryGetPolyline(out Polyline exact) ? null
            : curve.ToPolyline(double.Min(tolerances.Absolute, CalloutMark.PixelTolerance / pixels), tolerances.Angle, 0d, 0d);
        return sampled is not null && sampled.TryGetPolyline(out Polyline polyline) ? Paths(toSeq(polyline))
            : exact is not null ? Paths(toSeq(exact)) : [];
    }

    public IO<Seq<(SilhouetteType Kind, ComponentIndex Component, Seq<Point2d> Through)>> Silhouettes(GeometryBase geometry, SilhouetteType kinds,
        Tolerances tolerances, Seq<Plane> sections = default)
        => Calls.OnGeometry([geometry], (from token in cancelToken
                                         from traces in Scopes.Captured(() => _live.Filter(static source => source.View.IsPerspective).Match(
                                             Some: source => Silhouette.Compute(geometry, kinds, source.View.Camera.Origin, tolerances.Absolute, tolerances.Angle, sections, token),
                                             None: () => Silhouette.Compute(geometry, kinds, -_frame.ZAxis, tolerances.Absolute, tolerances.Angle, sections, token)) ?? [],
                                             static rows => rows.Select(static trace => trace?.Curve))
                                         select toSeq(traces).Bind(trace => trace?.Curve is { } curve
                                             ? Paths(curve, tolerances).Map(path => (Kind: trace.SilhouetteType, Component: trace.GeometryComponentIndex, Through: path))
                                             : []).Strict()).Bracket());

    public static Option<CalloutProjection> At(Plane plane, Point3d focus, double pointsPerUnit)
        => plane.IsValid && focus.IsValid && pointsPerUnit is > 0d and < double.PositiveInfinity
            ? Some(new CalloutProjection(plane with { Origin = focus }, pointsPerUnit, None, focus)) : None;

    public static Option<CalloutProjection> Fit(Plane plane, Point3d focus, Seq<Point3d> subject, double radius, Option<Curve> clip = default)
        => from local in Conversions.Present(plane.IsValid && focus.IsValid, plane with { Origin = focus })
           from offsets in subject.Traverse(point => PlanarOffset(local, point)).As()
           from scale in Fitted(offsets, radius, clip)
           select new CalloutProjection(local, scale, clip, focus);

    public static Option<(Func<Point2d, Point2d> Project, double Scale)> Fit(Seq<Point2d> subject, double radius, Option<Point2d> focus = default, Option<Curve> clip = default) {
        Seq<Point2d> points = subject.Strict();
        return from placed in Conversions.Present(!points.IsEmpty && points.ForAll(static point => point.IsValid) && focus.ForAll(static point => point.IsValid), points)
               let center = focus.IfNone(() => Center(placed))
               from scale in Fitted(placed.Map(point => point - center), radius, clip)
               select (Project: new Func<Point2d, Point2d>(point => point.IsValid ? new((point - center) * scale) : Point2d.Unset), Scale: scale);
    }

    private static Point2d Center(Seq<Point2d> points) {
        Box2d bounds = Box2d.Spanning(points.Map(static point => new Vector2d(point.X, point.Y)));
        return new Point2d(double.Lerp(bounds.X.T0, bounds.X.T1, 0.5d), double.Lerp(bounds.Y.T0, bounds.Y.T1, 0.5d));
    }

    private static Option<Vector2d> PlanarOffset(Plane plane, Point3d point)
        => point.IsValid && plane.ClosestParameter(point, out double x, out double y) ? Some(new Vector2d(x, y)) : None;

    public static Option<CalloutProjection> At(RhinoViewport viewport, Point3d focus, double zoom, Option<Point3d> calibration = default)
        => zoom is > 0d and < double.PositiveInfinity ? CalloutViewport.Of(viewport)
            .Bind(screen => Live(viewport, screen, focus, calibration, _ => Some(zoom), None)) : None;

    public static Option<CalloutProjection> Fit(RhinoViewport viewport, Point3d focus, Seq<Point3d> subject, double radius, Interval zoom,
        Option<Point3d> calibration = default, Option<Curve> clip = default)
        => CalloutViewport.Of(viewport).Bind(screen => Fit(viewport, screen, focus, subject, radius, zoom, calibration, clip));

    public static Option<CalloutProjection> Fit(RhinoViewport viewport, CalloutViewport screen, Point3d focus, Seq<Point3d> subject, double radius, Interval zoom,
        Option<Point3d> calibration = default, Option<Curve> clip = default)
        => Live(viewport, screen, focus, calibration, origin => subject.Traverse(point => screen.ProjectVisible(point)).As()
            .Bind(points => Fitted(points.Map(at => screen.Local(origin, at)), radius, clip, screen.Dpi, zoom)), clip);

    public static Option<CalloutProjection> FitEdges(RhinoViewport viewport, CalloutViewport screen, Point3d focus, Seq<Line> edges, double radius, Interval zoom,
        Option<Point3d> calibration = default, Option<Curve> clip = default)
        => Live(viewport, screen, focus, calibration, origin => Fitted(edges.Choose(screen.Segment)
            .Bind(span => Seq(screen.Local(origin, span.From), screen.Local(origin, span.To))), radius, clip, screen.Dpi, zoom), clip);

    private static Option<CalloutProjection> Live(RhinoViewport viewport, CalloutViewport screen, Point3d focus, Option<Point3d> calibration,
        Func<Point2d, Option<double>> fit, Option<Curve> clip)
        => from origin in screen.ProjectVisible(focus).Filter(_ => screen.Current(viewport))
           let sample = calibration.IfNone(focus)
           where screen.ProjectVisible(sample).IsSome
           from scale in fit(origin)
           from pixels in viewport.GetWorldToScreenScale(sample, out double pixelsPerUnit) && pixelsPerUnit is > 0d and < double.PositiveInfinity
               ? Some(pixelsPerUnit) : None
           let units = pixels * scale / screen.Dpi
           where units is > 0d and < double.PositiveInfinity
           select new CalloutProjection(screen.Camera with { Origin = focus }, units, clip, sample, scale, Some((View: screen, Origin: origin)));

    private static Option<double> Fitted(Seq<Vector2d> points, double radius, Option<Curve> clip, double dpi = 1d, Option<Interval> zoom = default)
        => zoom.ForAll(static range => range is { T0: > 0d, T1: < double.PositiveInfinity } && range.T0 <= range.T1)
            && !points.IsEmpty && points.ForAll(static point => point.IsValid) && radius is > 0d and < double.PositiveInfinity
            ? clip.Traverse(curve => LensOutline.Of(curve, radius * dpi)).As().Map(outline => points
                .Map(static point => (Point: point, point.Length)).Filter(static held => held.Length > 0d)
                .Map(held => radius * outline.Map(shape => shape.Reach(held.Point / held.Length)).IfNone(1d) / held.Length)
                .Min(double.PositiveInfinity)).Filter(static scale => scale is > 0d and < double.PositiveInfinity)
                .Map(scale => zoom.Map(range => double.Clamp(scale, range.T0, range.T1)).IfNone(scale))
            : None;
}

public readonly record struct CalloutViewport {
    private CalloutViewport(RhinoViewport view, ViewportScreen screen, Plane camera, Interval depth, double dpi)
        => (Id, Revision, Screen, Camera, IsPerspective, Depth, Dpi) = (view.Id, view.ChangeCounter, screen, camera, view.IsPerspectiveProjection, depth, dpi);

    public Guid Id { get; }
    public System.Drawing.Rectangle Port => Screen.Port;
    public Vector3d Forward => -Camera.ZAxis;
    public bool IsPerspective { get; }
    public double Dpi { get; private init; }
    internal Plane Camera { get; }
    private uint Revision { get; }
    private ViewportScreen Screen { get; }
    private Interval Depth { get; }

    public static Option<CalloutViewport> Of(RhinoViewport? viewport, double? dpi = null)
        => from view in Optional(viewport)
           let density = dpi ?? view.ParentView?.DisplayPipeline?.DpiScale ?? 1d
           where density is > 0d and < double.PositiveInfinity && view.Id != Guid.Empty
           from screen in Viewports.Screen(view)
           from camera in view.GetCameraFrame(out Plane frame) ? Some(frame) : None
           from depth in view.GetFrustum(out _, out _, out _, out _, out double near, out double far)
               ? Some(new Interval(near, far)) : None
           select new CalloutViewport(view, screen, camera, depth, density);

    internal bool Current(RhinoViewport viewport) => viewport.Id == Id && viewport.ChangeCounter == Revision && viewport.Bounds == Port;

    public CalloutViewport Scaled(double scale) => this with { Dpi = Dpi * scale };

    internal Vector2d Local(Point2d origin, Point2d client) => new((client.X - origin.X) / Dpi, (origin.Y - client.Y) / Dpi);

    public Option<Point2d> Project(Point3d point) => Screen.Project(point);

    internal Option<Point2d> ProjectVisible(Point3d point)
        => point.IsValid && Depth.IncludesParameter(-Camera.DistanceTo(point)) ? Project(point) : None;

    public Option<(double Length, double Facing)> Measure(Line edge, Plane face) {
        CalloutViewport view = this;
        return from span in Segment(edge)
               where face.IsValid && edge.IsValid
               let sight = view.IsPerspective ? new Line(view.Camera.Origin, face.Origin).UnitTangent : view.Forward
               where sight.IsValid && !sight.IsZero
               select (Length: span.From.DistanceTo(span.To) / view.Dpi, Facing: double.Abs(face.ZAxis * sight));
    }

    public Option<SKRect> ProjectBounds(Seq<Point3d> outline) {
        CalloutViewport view = this;
        return from first in outline.Head
               let bounds = Box2d.Spanning(view.Contour(outline.Add(first)).Bind(static span => Seq(
                   new Vector2d(span.From.X, span.From.Y), new Vector2d(span.To.X, span.To.Y))))
               let box = new SKRect((float)bounds.X.T0, (float)bounds.Y.T0, (float)bounds.X.T1, (float)bounds.Y.T1)
               where box is { Width: >= 0f and < float.PositiveInfinity, Height: >= 0f and < float.PositiveInfinity }
               select box;
    }

    [Description("Whether a plate, in points around the place a point of the model has on the screen, lies inside an outline of the model")]
    public bool Within(Point3d at, SKRect plate, Seq<Point3d> outline) {
        CalloutViewport view = this;
        return (from center in view.Project(at)
                from points in outline.Traverse(point => view.Project(point)).As()
                select Held(new SKRect((float)(center.X + plate.Left * view.Dpi), (float)(center.Y + plate.Top * view.Dpi),
                    (float)(center.X + plate.Right * view.Dpi), (float)(center.Y + plate.Bottom * view.Dpi)), points)).IfNone(noneValue: false);

        static bool Held(SKRect bounds, Seq<Point2d> points) {
            using SKPathBuilder path = new();
            path.AddPoly([.. points.Map(static point => new SKPoint((float)point.X, (float)point.Y))], close: true);
            using SKPath hole = path.Detach();
            path.AddRect(bounds, SKPathDirection.Clockwise);
            using SKPath area = path.Detach();
            using SKPath? outside = area.Op(hole, SKPathOp.Difference);
            return outside is { IsEmpty: true };
        }
    }

    public Option<Point3d> Unproject(RhinoViewport viewport, Point2d client, Plane plane)
        => Current(viewport) ? ViewportProjection.Lift(viewport, Port, client, plane) : None;

    internal Seq<(Point2d From, Point2d To)> Contour(Seq<Point3d> outline) {
        CalloutViewport view = this;
        return outline.Zip(outline.Count is 1 ? outline : outline.Skip(1)).Choose(span => view.Segment(new Line(span.First, span.Second)));
    }

    internal Option<(Point2d From, Point2d To)> Segment(Line edge) {
        CalloutViewport view = this;
        return edge.From.IsValid && edge.To.IsValid
            ? from span in Box2d.Slab(-Camera.DistanceTo(edge.From), edge.Direction * Forward, Depth)
              from first in view.Project(edge.PointAt(span.T0))
              from last in view.Project(edge.PointAt(span.T1))
              select (From: first, To: last)
            : None;
    }

    internal Point2d Client(Point2d origin, Vector2d offset) => new(origin.X + offset.X * Dpi, origin.Y - offset.Y * Dpi);

    internal Box2d Room(Point2d origin) => Local(origin, SKRect.Create(Port.Width, Port.Height));

    internal Box2d Local(Point2d origin, SKRect rect) {
        Vector2d bottom = Local(origin, new Point2d(rect.Left, rect.Bottom));
        Vector2d top = Local(origin, new Point2d(rect.Right, rect.Top));
        return new Box2d(new Interval(bottom.X, top.X), new Interval(bottom.Y, top.Y));
    }

    internal SKRect ClientBounds(Point2d origin, Box2d box) {
        Point2d top = Client(origin, new Vector2d(box.X.T0, box.Y.T1));
        Point2d bottom = Client(origin, new Vector2d(box.X.T1, box.Y.T0));
        return new SKRect((float)top.X, (float)top.Y, (float)bottom.X, (float)bottom.Y);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ViewportProjection {
    internal static Option<Point3d> Lift(RhinoViewport viewport, System.Drawing.Rectangle port, Point2d client, Plane plane)
        => Viewports.Sight(viewport, Viewports.ToParent(port, client))
            .Bind(sight => Intersection.LinePlane(sight, plane, out double station) && station is >= 0d and <= 1d ? Conversions.Present(sight.PointAt(station)) : None);

    extension(RhinoViewport viewport) {
        public Option<Transform> ToSheet(Rectangle3d sheet)
            => from screen in Viewports.Screen(viewport)
               let port = screen.Port
               where sheet.IsValid
               let corner = sheet.Plane with { Origin = sheet.Plane.PointAt(sheet.X.T0, sheet.Y.T1) }
               let projected = screen.Matrix * Transform.PlaneToPlane(Plane.WorldXY, corner)
                   * Transform.Scale(Plane.WorldXY, sheet.Width, -sheet.Height, 1d)
               let planar = new Transform {
                   M00 = projected.M00, M01 = projected.M01, M03 = projected.M03,
                   M10 = projected.M10, M11 = projected.M11, M13 = projected.M13,
                   M22 = 1d,
                   M30 = projected.M30, M31 = projected.M31, M33 = projected.M33,
               }
               from inverse in planar.TryGetInverse(out Transform mapped) ? Some(mapped) : None
               select inverse * Transform.Translation(port.Left, port.Top, 0d) * Transform.Scale(Plane.WorldXY, port.Width, port.Height, 1d);

        public Option<Point3d> Unproject(Point2d client, Plane plane)
            => Lift(viewport, viewport.Bounds, client, plane);

        public Option<SKRect> ProjectBounds(Seq<Point3d> outline)
            => CalloutViewport.Of(viewport, 1d).Bind(screen => screen.ProjectBounds(outline));
    }
}
