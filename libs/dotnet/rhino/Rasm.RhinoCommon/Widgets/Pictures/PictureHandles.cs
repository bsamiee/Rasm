using System.Numerics;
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

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PictureHandles {
    private static readonly Seq<UnitPoint> s_corners = [UnitPoint.Start, UnitPoint.TopTrailing, UnitPoint.BottomTrailing, UnitPoint.BottomLeading];
    private static readonly Seq<double> s_divisions = [0d, 1d / 3d, 0.5d, 2d / 3d, 1d];
    private static readonly Seq<(double Across, double Down)> s_grid = s_divisions.Bind(static across =>
        s_divisions.Map(down => (across, down))).Strict();

    extension(Rectangle3d sheet) {
        private Interval Down => new(sheet.Y.T1, sheet.Y.T0);

        public Point3d PointAt(UnitPoint point) => sheet.PointAt((float)point.X, 1d - (float)point.Y);

        private ScalarPoint PointAt(Scalar across, Scalar down)
            => ScalarPoint.On(sheet.Plane, sheet.X.T0 + across * (sheet.X.T1 - sheet.X.T0), sheet.Down.T0 + down * (sheet.Down.T1 - sheet.Down.T0));

        public Option<UnitPoint> CoordinatesAt(Point3d point)
            => sheet.Width > 0d && sheet.Height > 0d && sheet.Plane.ClosestParameter(point, out double x, out double y)
                ? (Fraction.Validated((float)sheet.X.NormalizedParameterAt(x)), Fraction.Validated((float)sheet.Down.NormalizedParameterAt(y)))
                    .Apply(static (across, down) => new UnitPoint(across, down)).As().ToOption()
                : None;

        public Rectangle3d Cropped(UnitRect region)
            => new(sheet.Plane, sheet.X.ParameterIntervalAt(new Interval((float)region.Low.X, (float)region.High.X)),
                sheet.Y.ParameterIntervalAt(new Interval(1d - (float)region.High.Y, 1d - (float)region.Low.Y)));

        public Option<Line> CrossSection(UnitPoint point, Vector3d direction) {
            Vector2d origin = new(sheet.X.ParameterAt((float)point.X), sheet.Down.ParameterAt((float)point.Y));
            Vector2d run = new(direction * sheet.Plane.XAxis, direction * sheet.Plane.YAxis);
            return sheet.IsValid && run.IsValid && run.Length > 0d
                ? new Box2d(sheet.X, sheet.Y).Clipped(origin, run, new Interval(double.NegativeInfinity, double.PositiveInfinity))
                    .Filter(static span => span.T0 < span.T1).Map(span => new Line(At(span.T0), At(span.T1)))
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
                Input = new PartInput.Press(edit) { Key = key },
                Style = new WidgetStyle { Fill = Some(WidgetPaint.Transparent), Stroke = Some(WidgetPaint.Transparent) },
            };

        public Handle Point(Bound<UnitPoint> at) => Handles.Of(sheet.Dragged(at, sheet.SnapPoints));

        public Handle Point(Bound<Vector2> at) => Handles.Of(sheet.Dragged(at, sheet.SnapPoints));

        public Widget Line(Bound<UnitLine> line)
            => sheet.Edited(line, [(0, 1), (2, 3)], false, [
                line.Part(new Key.Named(nameof(UnitLine.From)), static held => held.From, static (held, from) => held with { From = from }),
                line.Part(new Key.Named(nameof(UnitLine.To)), static held => held.To, static (held, to) => held with { To = to }),
            ]);

        public Widget Area(Bound<UnitRect> area)
            => sheet.Edited(area, [(0, 1), (2, 1), (2, 3), (0, 3)], true, [
                area.Part(new Key.Named(nameof(UnitRect.Low)), static held => held.Low, static (held, low) => held with { Low = low }),
                area.Part(new Key.Named(nameof(UnitRect.High)), static held => held.High, static (held, high) => held with { High = high }),
            ]);

        private Widget Edited(Bound shape, Seq<(int Across, int Down)> vertices, bool closed, Seq<Bound<UnitPoint>> grips)
            => new WidgetPart(new Primitive.Path(vertices.Map(vertex => sheet.Placed(shape, vertex.Across, vertex.Down))) { Closed = closed }) { Role = WidgetRole.Line }
               + Monoid.combine(sheet.HandlesFor(grips).Map(static handle => (Widget)handle));

        public Seq<Handle> Corners(Bound<UnitRect> area, Func<UnitRect, UnitPoint, UnitPoint, UnitRect> resize)
            => sheet.HandlesFor(s_corners.Map((corner, index) => area.Part(new Key.Ordinal((uint)index),
                held => Corner(held, corner), (held, moved) => resize(held, Corner(held, new UnitPoint(corner.X.Complement, corner.Y.Complement)), moved))));

        private Seq<Handle> HandlesFor(Seq<Bound<UnitPoint>> points) {
            Seq<Point3d> snaps = sheet.SnapPoints;
            return points.Map(point => Handles.Of(sheet.Dragged(point, snaps)));
        }

        public Widget Sized(Bound<UnitPoint> center, (Bound Width, Bound Height) size) {
            PartFrame.Facing origin = new(sheet.Placed(center, 0, 1));
            Guide guide = sheet.Planar;
            return (Widget)sheet.Point(center) + Monoid.combine(Seq(
                (Value: size.Width, Axis: Axes.X, Extent: sheet.Width), (Value: size.Height, Axis: Axes.Y, Extent: sheet.Height))
                .Bind(row => Seq(-0.5d, 0.5d).Map(side => (Widget)Handles.Of(new Drag(new Motion.Translate(row.Value, sheet.Plane, row.Axis).Times(side * row.Extent)) {
                    Guide = guide,
                }).Gripped(grip => grip with { Frame = origin, Primitives = [new Primitive.Grip(ScalarPoint.Origin)] }))));
        }

        public Widget Contour(PixelExtent extent, DistanceField.Placed boundary, WidgetStyle? style = null) {
            double x = sheet.Width / extent.Width;
            double y = sheet.Height / extent.Height;
            Rhino.Geometry.Plane plane = sheet.Plane with { Origin = sheet.PointAt(boundary.Center.X / extent.Width, 1d - boundary.Center.Y / extent.Height) };
            Transform mapped = Transform.PlaneToPlane(Rhino.Geometry.Plane.WorldXY, plane) * Transform.Scale(Rhino.Geometry.Plane.WorldXY, x, y, 1d)
                * Transform.Rotation(-(double)boundary.Rotation.Radians, Vector3d.ZAxis, Point3d.Origin);
            return new WidgetPart(new Primitive.Built((mapped, boundary.Field), _ => IO.lift(() => Outline(boundary.Field, mapped)))) {
                Role = WidgetRole.Line, Style = style ?? WidgetStyle.Empty,
            };
        }

        public Widget Each(Seq<Bound> values)
            => Monoid.combine(values.Map(value => value switch {
                Bound<UnitPoint> at => (Widget)sheet.Point(at),
                Bound<Vector2> share => sheet.Point(share),
                Bound<UnitLine> line => sheet.Line(line),
                Bound<UnitRect> area => sheet.Area(area),
                _ => Widget.Empty,
            }));

        private Guide Planar => new() { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(sheet.Plane)) };

        private Seq<Point3d> SnapPoints => s_grid.Map(at => sheet.PointAt(at.Across, 1d - at.Down)).Strict();

        private Drag Dragged(Bound at, Seq<Point3d> snaps)
            => new(new Motion.Translate(at, sheet.Plane, Axes.XY) {
                Spans = at.Rows.Map(rows => rows.Map((row, index) => Span(index is 0 ? sheet.X : sheet.Down, row.Range))).IfFail([]),
            }) { Guide = sheet.Planar, SnapPoints = snaps };

        private ScalarPoint Placed(Bound bound, int across, int down)
            => sheet.PointAt(bound.Number(across), bound.Number(down));
    }

    internal static Seq<UnitPoint> CornersOf(UnitRect area) => s_corners.Map(corner => Corner(area, corner));

    private static (Scalar, Scalar) Span(Interval basis, Interval range) => (basis.ParameterAt(range.T0), basis.ParameterAt(range.T1));

    private static UnitPoint Corner(UnitRect area, UnitPoint at)
        => new(at.X == Fraction.MinValue ? area.Low.X : area.High.X, at.Y == Fraction.MinValue ? area.Low.Y : area.High.Y);

    private static Seq<GeometryBase> Outline(DistanceField field, Transform transform) {
        Curve? curve = field switch {
            DistanceField.Ellipse { Exponent: 2f, Half: { X: > 0f, Y: > 0f } half } => new Ellipse(Rhino.Geometry.Plane.WorldXY, half.X, half.Y).ToNurbsCurve(),
            DistanceField.Box { Half: { X: > 0f, Y: > 0f } half, Roundness: var share } => BoxCurve(half, share * float.Min(half.X, half.Y)),
            DistanceField.Ellipse or DistanceField.Box or DistanceField.Empty or DistanceField.Polygon or DistanceField.Ring or DistanceField.Cross
                or DistanceField.Heart or DistanceField.Triangle or DistanceField.Capsule or DistanceField.Placed or DistanceField.Inverted
                or DistanceField.Union or DistanceField.Difference or DistanceField.Intersection or DistanceField.Morph => null,
        };
        return Optional(curve).Bind(shape => {
            bool placed = shape.IsClosed && shape.IsValid && shape.Transform(transform);
            Conversions.Present(!placed, shape).Iter(static rejected => rejected.Dispose());
            return Conversions.Present<GeometryBase>(placed, shape);
        }).ToSeq();
    }

    private static Curve BoxCurve(Vector2 half, float radius)
        => radius is 0f ? new Rectangle3d(Rhino.Geometry.Plane.WorldXY, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y)).ToNurbsCurve()
            : RoundedBox(half - new Vector2(radius), radius);

    private static PolyCurve RoundedBox(Vector2 inside, double radius) {
        const double Turn = double.Pi / 2d;
        Seq<Arc> quarters = Seq((1, 1), (-1, 1), (-1, -1), (1, -1)).Map((corner, at) =>
            new Arc(new Circle(new Point3d(corner.Item1 * inside.X, corner.Item2 * inside.Y, 0d), radius), new Interval(at * Turn, (at + 1) * Turn)));
        PolyCurve outline = new();
        quarters.Zip(quarters.Tail.Add(quarters[0])).Iter(pair => {
            _ = outline.Append(pair.First);
            Line side = new(pair.First.EndPoint, pair.Second.StartPoint);
            _ = Conversions.Present(side.Length > Rhino.RhinoMath.ZeroTolerance, side).Iter(line => _ = outline.Append(line));
        });
        return outline;
    }
}
