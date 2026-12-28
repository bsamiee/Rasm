using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PictureHandles {
    private static readonly Seq<UnitPoint> s_corners = [UnitPoint.Start, UnitPoint.TopTrailing, UnitPoint.BottomTrailing, UnitPoint.BottomLeading];
    private static readonly Seq<Fraction> s_divisions = toSeq(Fraction.Partition(4).Add(Fraction.Half).OrderBy(static at => (float)at)).Strict();
    private static readonly Seq<UnitPoint> s_grid = s_divisions.Bind(static across => s_divisions.Map(down => new UnitPoint(across, down))).Strict();

    extension(Rectangle3d sheet) {
        private Interval Down => new(sheet.Y.T1, sheet.Y.T0);
        private bool HasArea => sheet.IsValid && sheet.Width > 0d && sheet.Height > 0d;

        public Point3d PointAt(UnitPoint point) => sheet.PointAt((float)point.X, 1d - (float)point.Y);

        private ScalarPoint Placed(Bound<UnitPoint> across, Bound<UnitPoint> down)
            => ScalarPoint.On(sheet.Plane, sheet.X.T0 + across.Number() * sheet.Width, sheet.Y.T1 - down.Number(1) * sheet.Height);

        public Option<UnitPoint> CoordinatesAt(Point3d point)
            => sheet.HasArea && sheet.Plane.ClosestParameter(point, out double x, out double y)
                ? (Fraction.Validated((float)sheet.X.NormalizedParameterAt(x)), Fraction.Validated((float)sheet.Down.NormalizedParameterAt(y)))
                    .Apply(static (across, down) => new UnitPoint(across, down)).As().ToOption()
                : None;

        public Rectangle3d Cropped(UnitRect region)
            => new(sheet.Plane, sheet.X.ParameterIntervalAt(new Interval((float)region.Low.X, (float)region.High.X)),
                sheet.Y.ParameterIntervalAt(new Interval(1d - (float)region.High.Y, 1d - (float)region.Low.Y)));

        public Option<Line> CrossSection(UnitPoint point, Vector3d direction, Option<UnitRect> clip = default) {
            Rectangle3d region = clip.Map(area => sheet.Cropped(area)).IfNone(sheet);
            Vector2d origin = new(sheet.X.ParameterAt((float)point.X), sheet.Down.ParameterAt((float)point.Y));
            Vector2d run = new(direction * sheet.Plane.XAxis, direction * sheet.Plane.YAxis);
            return region.HasArea && run.Unitize()
                ? new Box2d(region.X, region.Y).Clip(origin, run, new Interval(double.NegativeInfinity, double.PositiveInfinity))
                    .Bind(span => Conversions.Present(new Line(At(span.T0), At(span.T1))))
                : None;

            Point3d At(double at) => sheet.Plane.PointAt(origin.X + at * run.X, origin.Y + at * run.Y);
        }

        internal Seq<Point3d> CornerPoints => s_corners.Map(point => sheet.PointAt(point));

        public Primitive.Path Outline() => new(sheet.CornerPoints.Map(static point => (ScalarPoint)point)) { Closed = true };

        public Widget Brackets(double points, WidgetStyle style)
            => new(s_corners.Map(corner => new WidgetPart(new Primitive.Path(
                new ScalarPoint(points * (1d - 2d * (float)corner.X), 0d, 0d), ScalarPoint.Origin, new ScalarPoint(0d, points * (2d * (float)corner.Y - 1d), 0d))) {
                Frame = new PartFrame.Sized(sheet.Plane with { Origin = sheet.PointAt(corner) }), Style = style,
            }));

        public WidgetPart Pick(StateEdit edit, Option<Key> key = default)
            => new(sheet.Outline()) {
                Input = sheet.HasArea ? new PartInput.Press(edit) { Key = key } : new PartInput.Passive(),
                Style = new WidgetStyle { Fill = Some(WidgetPaint.Transparent), Stroke = Some(WidgetPaint.Transparent) },
            };

        public Handle Point(Bound<UnitPoint> at, Option<Seq<UnitPoint>> snaps = default) => Handles.Of(sheet.Dragged(at, sheet.SnapsAt(snaps)));

        public Handle Point(Bound<System.Numerics.Vector2> at, Option<Seq<UnitPoint>> snaps = default) => Handles.Of(sheet.Dragged(at, sheet.SnapsAt(snaps)));

        public Widget Line(Bound<UnitLine> line, Option<Seq<UnitPoint>> snaps = default)
            => sheet.Edited(line,
                (nameof(UnitLine.From), static held => held.From, static (held, from) => held with { From = from }),
                (nameof(UnitLine.To), static held => held.To, static (held, to) => held with { To = to }), closed: false, snaps);

        public Widget Area(Bound<UnitRect> area, Option<Seq<UnitPoint>> snaps = default)
            => sheet.Edited(area,
                (nameof(UnitRect.Low), static held => held.Low, static (held, low) => held with { Low = low }),
                (nameof(UnitRect.High), static held => held.High, static (held, high) => held with { High = high }), closed: true, snaps);

        private Widget Edited<T>(Bound<T> edited, (string Name, Func<T, UnitPoint> Read, Func<T, UnitPoint, Fin<T>> Write) start,
            (string Name, Func<T, UnitPoint> Read, Func<T, UnitPoint, Fin<T>> Write) end, bool closed, Option<Seq<UnitPoint>> snaps) where T : notnull {
            Bound<UnitPoint> from = edited.Part(new Key.Named(start.Name), start.Read, start.Write);
            Bound<UnitPoint> to = edited.Part(new Key.Named(end.Name), end.Read, end.Write);
            ScalarPoint first = sheet.Placed(from, from);
            ScalarPoint last = sheet.Placed(to, to);
            Seq<ScalarPoint> vertices = closed ? [first, sheet.Placed(to, from), last, sheet.Placed(from, to)] : [first, last];
            return new WidgetPart(new Primitive.Path(vertices) { Closed = closed }) { Role = WidgetRole.Line }
                + Monoid.combine(sheet.HandlesFor([from, to], snaps).Map(static handle => (Widget)handle));
        }

        public Seq<Handle> Corners(Bound<UnitRect> area, Func<UnitRect, UnitPoint, UnitPoint, UnitRect> resize, Option<Seq<UnitPoint>> snaps = default)
            => sheet.HandlesFor(s_corners.Map((corner, index) => area.Part(new Key.Ordinal((uint)index),
                held => held.At(corner), (held, moved) => resize(held, held.At(new UnitPoint(corner.X.Complement, corner.Y.Complement)), moved))), snaps);

        private Seq<Handle> HandlesFor(Seq<Bound<UnitPoint>> points, Option<Seq<UnitPoint>> grid) {
            Seq<Point3d> snaps = sheet.SnapsAt(grid);
            return points.Map(point => Handles.Of(sheet.Dragged(point, snaps)));
        }

        public Widget Sized(Bound<UnitPoint> center, (Bound Width, Bound Height) size, Option<Seq<UnitPoint>> snaps = default) {
            PartFrame.Facing origin = new(sheet.Placed(center, center));
            Guide guide = sheet.Planar;
            return (Widget)sheet.Point(center, snaps) + Monoid.combine(Seq(
                (Value: size.Width, Axis: Axes.X, Extent: sheet.Width), (Value: size.Height, Axis: Axes.Y, Extent: sheet.Height))
                .Bind(row => Seq(-0.5d, 0.5d).Map(side => (Widget)Handles.Of(new Drag(new Motion.Translate(row.Value, sheet.Plane, row.Axis).Times(side * row.Extent)) {
                    Guide = guide,
                }).Gripped(grip => grip with { Frame = origin, Primitives = [new Primitive.Grip(ScalarPoint.Origin)] })))
                .Map(static (handle, index) => handle.In(new Key.Ordinal((uint)index))));
        }

        public Widget Contour(PixelExtent extent, DistanceField.Placed boundary, WidgetStyle? style = null, Option<UnitRect> clip = default) {
            Rectangle3d region = clip.Map(area => sheet.Cropped(area)).IfNone(sheet);
            Plane plane = sheet.Plane with { Origin = sheet.PointAt(0d, 1d) };
            Transform mapped = Transform.PlaneToPlane(Plane.WorldXY, plane)
                * Transform.Scale(Plane.WorldXY, sheet.Width / extent.Width, -sheet.Height / extent.Height, 1d);
            return !region.HasArea ? Widget.Empty : new WidgetPart(new Primitive.Built((mapped, boundary, region), conditions => IO.lift(() =>
                Contours(boundary, mapped, region, conditions.Tolerances.Absolute)))) {
                Role = WidgetRole.Line, Style = style ?? WidgetStyle.Empty,
            };
        }

        public Widget Each(Seq<Bound> values, Option<Seq<UnitPoint>> snaps = default)
            => Monoid.combine(values.Map(value => value switch {
                Bound<UnitPoint> at => (Widget)sheet.Point(at, snaps),
                Bound<System.Numerics.Vector2> share => sheet.Point(share, snaps),
                Bound<UnitLine> line => sheet.Line(line, snaps),
                Bound<UnitRect> area => sheet.Area(area, snaps),
                _ => Widget.Empty,
            }));

        private Guide Planar => new() { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(sheet.Plane)) };

        private Seq<Point3d> SnapsAt(Option<Seq<UnitPoint>> grid)
            => grid.Map(static points => points.Distinct()).IfNone(s_grid).Map(at => sheet.PointAt(at)).Strict();

        private Drag Dragged(Bound at, Seq<Point3d> snaps)
            => new(new Motion.Translate(at, sheet.Plane, Axes.XY) {
                Spans = at.Rows.Map(rows => rows.Map((row, index) => Span(index is 0 ? sheet.X : sheet.Down, row.Finite))).IfFail([]),
            }) { Guide = sheet.Planar, SnapPoints = snaps };
    }

    internal static Seq<UnitPoint> CornersOf(UnitRect area) => s_corners.Map(area.At);

    private static (Scalar, Scalar) Span(Interval basis, Interval range) => (basis.ParameterAt(range.T0), basis.ParameterAt(range.T1));

    private static Seq<GeometryBase> Contours(DistanceField field, Transform transform, Rectangle3d region, double tolerance)
        => field switch {
            DistanceField.Placed placed => Contours(placed.Field, transform * Transform.Translation(placed.Center.X, placed.Center.Y, 0d)
                * Transform.Rotation((double)placed.Rotation.Radians, Vector3d.ZAxis, Point3d.Origin), region, tolerance),
            DistanceField.Inverted inverted => Contours(inverted.Field, transform, region, tolerance),
            DistanceField.Morph { Progress: 0f, First: var first } => Contours(first, transform, region, tolerance),
            DistanceField.Morph { Progress: 1f, Second: var second } => Contours(second, transform, region, tolerance),
            _ => Curves(field).Bind(make => {
                using Curve? source = make();
                bool deformable = source is { IsDeformable: true };
                using NurbsCurve? converted = deformable ? null : source?.ToNurbsCurve();
                return (deformable ? source : converted) is { IsClosed: true, IsValid: true } curve && curve.Transform(transform)
                    ? Clipped(curve, region, tolerance) : Seq<GeometryBase>();
            }).Strict(),
        };

    private static Seq<Func<Curve?>> Curves(DistanceField field)
        => field switch {
            DistanceField.Ellipse { Exponent: 2f, Half: var half } => [() => new Ellipse(Plane.WorldXY, half.X, half.Y).ToNurbsCurve()],
            DistanceField.Ellipse { Exponent: 1f, Half: var half } => [
                () => new PolylineCurve([new Point3d(half.X, 0d, 0d), new Point3d(0d, half.Y, 0d), new Point3d(-half.X, 0d, 0d),
                    new Point3d(0d, -half.Y, 0d), new Point3d(half.X, 0d, 0d)]),
            ],
            DistanceField.Box { Half: { X: > 0f, Y: > 0f } half, Roundness: >= 0f and <= 1f and var rounding }
                => [() => BoxCurve(half, rounding * float.Min(half.X, half.Y))],
            DistanceField.Ring { Outline: { Exponent: 2f, Half: var half }, Inset: > 0f and var inset } when half.X == half.Y
                => Seq(half.X, half.X * (1f - inset)).Filter(static radius => radius > 0f)
                    .Map<Func<Curve?>>(static radius => () => new Circle(Plane.WorldXY, radius).ToNurbsCurve()),
            DistanceField.Triangle { Half: var half, Apex: var apex, Roundness: 0f } => [() => new PolylineCurve([
                new Point3d(-half.X, -half.Y, 0d), new Point3d(half.X, -half.Y, 0d), new Point3d(apex * half.X, half.Y, 0d), new Point3d(-half.X, -half.Y, 0d),
            ])],
            DistanceField.Empty or DistanceField.Ellipse or DistanceField.Box or DistanceField.Polygon or DistanceField.Ring
                or DistanceField.Cross or DistanceField.Heart or DistanceField.Triangle or DistanceField.Capsule or DistanceField.Placed or DistanceField.Inverted
                or DistanceField.Union or DistanceField.Difference or DistanceField.Intersection or DistanceField.Morph => [],
        };

    private static Seq<GeometryBase> Clipped(Curve curve, Rectangle3d region, double tolerance) {
        using NurbsCurve edge = region.ToNurbsCurve();
        using CurveIntersections? hits = Intersection.CurveCurve(curve, edge, tolerance, tolerance);
        Interval domain = curve.Domain;
        Seq<double> cuts = toSeq(Conversions.Rows(hits).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA))
            .Filter(at => domain.IncludesParameter(at, strict: true)).Distinct().Order()).Strict();
        return Conversions.Rows<GeometryBase>(domain.T0.Cons(cuts).Zip(cuts.Add(domain.T1), static (from, to) => new Interval(from, to))
            .Filter(span => region.Contains(curve.PointAt(span.Mid)) is PointContainment.Inside or PointContainment.Coincident)
            .Map(span => curve.Trim(span)));
    }

    private static Curve? BoxCurve(System.Numerics.Vector2 half, float radius) {
        Rectangle3d bounds = new(Plane.WorldXY, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y));
        return radius switch {
            0f => bounds.ToNurbsCurve(),
            _ when radius < float.Min(half.X, half.Y) => Curve.CreateArcCornerRectangle(bounds, radius),
            _ when half.X == half.Y => new ArcCurve(new Circle(Plane.WorldXY, radius)),
            _ => Capsule(half - new System.Numerics.Vector2(radius), radius),
        };
    }

    private static PolyCurve Capsule(System.Numerics.Vector2 reach, double radius) {
        Point3d center = new(reach.X, reach.Y, 0d);
        double turn = double.Atan2(reach.Y, reach.X) - double.Pi / 2d;
        Arc near = new(new Circle(center, radius), new Interval(turn, turn + double.Pi));
        Arc far = new(new Circle(Point3d.Origin - (center - Point3d.Origin), radius), new Interval(turn + double.Pi, turn + double.Tau));
        PolyCurve outline = new();
        _ = outline.Append(near);
        _ = outline.Append(new Line(near.EndPoint, far.StartPoint));
        _ = outline.Append(far);
        _ = outline.Append(new Line(far.EndPoint, near.StartPoint));
        return outline;
    }
}
