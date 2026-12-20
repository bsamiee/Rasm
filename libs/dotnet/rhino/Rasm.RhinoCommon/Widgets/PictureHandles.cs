using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PictureHandles {
    private static readonly Seq<double> s_thirds = [0d, 1d / 3d, 0.5d, 2d / 3d, 1d];
    private static readonly WidgetPaint s_transparent = new WidgetPaint.Hsv(0d, 0d, 0d, 0d);

    extension(Rectangle3d sheet) {
        public Point3d PointAt(UnitPoint point) => sheet.PointAt((float)point.X, 1d - (float)point.Y);

        public Option<UnitPoint> CoordinatesAt(Point3d point)
            => sheet.Width > 0d && sheet.Height > 0d && sheet.Plane.ClosestParameter(point, out double x, out double y)
                ? (Fraction.Validated((float)sheet.X.NormalizedParameterAt(x)), Fraction.Validated((float)sheet.Y.NormalizedParameterAt(y)))
                    .Apply(static (across, up) => new UnitPoint(across, up.Complement)).As().ToOption()
                : None;

        public Rectangle3d Cropped(UnitRect region)
            => new(sheet.Plane, new Interval(sheet.X.ParameterAt((float)region.Low.X), sheet.X.ParameterAt((float)region.High.X)),
                new Interval(sheet.Y.ParameterAt(1d - (float)region.High.Y), sheet.Y.ParameterAt(1d - (float)region.Low.Y)));

        public Primitive.Path Outline() => new(toSeq(Range(0, 4)).Map(index => (ScalarPoint)sheet.Corner(index))) { Closed = true };

        public WidgetPart Pick(StateEdit edit, Option<Key> key = default)
            => new(sheet.Outline()) {
                Input = new PartInput.Press(edit) { Key = key },
                Style = new WidgetStyle { Fill = Some(s_transparent), Stroke = Some(s_transparent) },
            };

        public Handle Point(Bound<UnitPoint> at) => Handles.Of(sheet.Dragged(at));

        public Handle Point(Bound<Vector2> at) => Handles.Of(sheet.Dragged(at));

        public Widget Line(Bound<UnitLine> line)
            => new WidgetPart(new Primitive.Path(sheet.Placed(line, 0, 1), sheet.Placed(line, 2, 3))) { Role = WidgetRole.Line }
                + Handles.Of(sheet.Dragged(line.Part(new Key.Named(nameof(UnitLine.From)), static held => held.From, static (held, from) => held with { From = from })))
                + Handles.Of(sheet.Dragged(line.Part(new Key.Named(nameof(UnitLine.To)), static held => held.To, static (held, to) => held with { To = to })));

        public Widget Area(Bound<UnitRect> area)
            => new WidgetPart(new Primitive.Path(sheet.Placed(area, 0, 1), sheet.Placed(area, 2, 1), sheet.Placed(area, 2, 3), sheet.Placed(area, 0, 3)) { Closed = true }) {
                Role = WidgetRole.Line,
            }
                + Handles.Of(sheet.Dragged(area.Part(new Key.Named(nameof(UnitRect.Low)), static held => held.Low, static (held, low) => held with { Low = low })))
                + Handles.Of(sheet.Dragged(area.Part(new Key.Named(nameof(UnitRect.High)), static held => held.High, static (held, high) => held with { High = high })));

        public Seq<Handle> Corners(Bound<UnitRect> area, Func<UnitRect, UnitPoint, UnitPoint, UnitRect> resize)
            => Seq((Right: false, Bottom: false), (Right: true, Bottom: false), (Right: true, Bottom: true), (Right: false, Bottom: true))
                .Map((corner, index) => Handles.Of(sheet.Dragged(area.Part(new Key.Ordinal((uint)index),
                    held => new UnitPoint(corner.Right ? held.High.X : held.Low.X, corner.Bottom ? held.High.Y : held.Low.Y),
                    (held, moved) => resize(held, new UnitPoint(corner.Right ? held.Low.X : held.High.X, corner.Bottom ? held.Low.Y : held.High.Y), moved)))));

        public Widget Sized(Bound<UnitPoint> center, (Bound Width, Bound Height) size) {
            ScalarPoint origin = sheet.Placed(center, 0, 1);
            return (Widget)sheet.Point(center) + Monoid.combine(Seq(
                    (Value: size.Width, Axis: Axes.X, Span: sheet.Width / 2d), (Value: size.Height, Axis: Axes.Y, Span: sheet.Height / 2d))
                .Bind(row => Seq(-row.Span, row.Span).Map(span => {
                    Motion move = new Motion.Translate(row.Value, sheet.Plane, row.Axis).Times(span);
                    return (Widget)Handles.Of(new Drag(move) {
                        Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(sheet.Plane)) },
                    }).Gripped(grip => grip with { Frame = new PartFrame.Facing(origin), Primitives = [new Primitive.Grip(ScalarPoint.Origin)] });
                })));
        }

        public Widget Contour(PixelExtent extent, DistanceField.Placed boundary, WidgetStyle? style = null) {
            double x = sheet.Width / extent.Width;
            double y = sheet.Height / extent.Height;
            Rhino.Geometry.Plane plane = sheet.Plane with { Origin = sheet.Plane.PointAt(sheet.X.T0 + x * boundary.Center.X, sheet.Y.T1 - y * boundary.Center.Y) };
            Transform mapped = Transform.PlaneToPlane(Rhino.Geometry.Plane.WorldXY, plane) * Transform.Scale(Rhino.Geometry.Plane.WorldXY, x, y, 1d)
                * Transform.Rotation(-(double)boundary.Rotation.Radians, Vector3d.ZAxis, Point3d.Origin);
            Curve? Outline() => boundary.Field switch {
                DistanceField.Ellipse { Half: { X: > 0f, Y: > 0f } half, Exponent: 2f } => new Ellipse(Rhino.Geometry.Plane.WorldXY, half.X, half.Y).ToNurbsCurve(),
                DistanceField.Box { Half: { X: > 0f, Y: > 0f } } box => BoxCurve(box),
                DistanceField.Ellipse or DistanceField.Box or DistanceField.Empty or DistanceField.Polygon or DistanceField.Ring or DistanceField.Cross
                    or DistanceField.Heart or DistanceField.Triangle or DistanceField.Capsule or DistanceField.Placed or DistanceField.Inverted
                    or DistanceField.Union or DistanceField.Difference or DistanceField.Intersection or DistanceField.Morph => null,
            };

            Seq<GeometryBase> Placed() => Optional(Outline()).Bind(shape => {
                bool placed = shape.IsClosed && shape.IsValid && shape.Transform(mapped);
                _ = Conversions.Present(!placed, shape).Iter(static rejected => rejected.Dispose());
                return Conversions.Present<GeometryBase>(placed, shape);
            }).ToSeq();

            return new WidgetPart(new Primitive.Built((sheet, extent, boundary), _ => IO.lift(Placed))) { Role = WidgetRole.Line, Style = style ?? WidgetStyle.Empty };
        }

        public Widget Each(Seq<Bound> values)
            => Monoid.combine(values.Map(value => value switch {
                Bound<UnitPoint> at => (Widget)sheet.Point(at),
                Bound<Vector2> share => sheet.Point(share),
                Bound<UnitLine> line => sheet.Line(line),
                Bound<UnitRect> area => sheet.Area(area),
                _ => Widget.Empty,
            }));

        private Drag Dragged(Bound at)
            => new(new Motion.Translate(at, sheet.Plane, Axes.XY) {
                Spans = at.Rows.Map(rows => rows.Map((row, index) => index switch {
                    0 => ((Scalar)(sheet.X.T0 + row.Range.T0 * sheet.X.Length), (Scalar)(sheet.X.T0 + row.Range.T1 * sheet.X.Length)),
                    _ => ((Scalar)(sheet.Y.T1 - row.Range.T0 * sheet.Y.Length), (Scalar)(sheet.Y.T1 - row.Range.T1 * sheet.Y.Length)),
                })).IfFail(Seq<(Scalar, Scalar)>()),
            }) {
                Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(sheet.Plane)) },
                SnapPoints = s_thirds.Bind(x => s_thirds.Map(y => sheet.Plane.PointAt(sheet.X.ParameterAt(x), sheet.Y.ParameterAt(1d - y)))).Strict(),
            };

        private ScalarPoint Placed(Bound bound, int across, int down)
            => ScalarPoint.On(sheet.Plane, sheet.X.T0 + bound.Number(across) * sheet.X.Length, sheet.Y.T1 - bound.Number(down) * sheet.Y.Length);
    }

    private static Curve BoxCurve(DistanceField.Box box) {
        Vector2 half = box.Half;
        double radius = box.Roundness * float.Min(half.X, half.Y);
        return radius is 0d
            ? new Rectangle3d(Rhino.Geometry.Plane.WorldXY, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y)).ToNurbsCurve()
            : RoundedBox(half - new Vector2((float)radius), radius);
    }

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
