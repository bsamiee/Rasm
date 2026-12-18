using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PictureHandles {
    private static readonly Seq<double> s_thirds = [0d, 1d / 3d, 0.5d, 2d / 3d, 1d];

    extension(Rectangle3d sheet) {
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
            Plane plane = sheet.Plane with { Origin = sheet.Plane.PointAt(sheet.X.T0 + x * boundary.Center.X, sheet.Y.T1 - y * boundary.Center.Y) };
            Transform mapped = Transform.PlaneToPlane(Plane.WorldXY, plane) * Transform.Scale(Plane.WorldXY, x, y, 1d)
                * Transform.Rotation(-(double)boundary.Rotation.Radians, Vector3d.ZAxis, Point3d.Origin);
            return (boundary.Field switch {
                DistanceField.Ellipse { Half: var half, Exponent: 2f } => Optional<Curve>(new Ellipse(Plane.WorldXY, half.X, half.Y).ToNurbsCurve()),
                DistanceField.Box { Half: { X: > 0f, Y: > 0f } } box => BoxCurve(box),
                _ => None,
            }).Map(curve => {
                bool placed = curve.Transform(mapped);
                _ = Conversions.Present(!placed, curve).Iter(static rejected => rejected.Dispose());
                return placed ? (Widget)new WidgetPart(new Primitive.Geometry(curve)) { Role = WidgetRole.Line, Style = style ?? WidgetStyle.Empty } : Widget.Empty;
            }).IfNone(Widget.Empty);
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

    private static Option<Curve> BoxCurve(DistanceField.Box box) {
        Vector2 half = box.Half;
        double radius = box.Roundness * float.Min(half.X, half.Y);
        return radius is 0d
            ? Optional<Curve>(new Rectangle3d(Plane.WorldXY, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y)).ToNurbsCurve())
            : RoundedBox(half - new Vector2((float)radius), radius);
    }

    private static Option<Curve> RoundedBox(Vector2 inside, double radius) {
        double turn = double.Pi / 2d;
        Seq<Arc> quarters = Seq((1, 1), (-1, 1), (-1, -1), (1, -1)).Map((corner, at) =>
            new Arc(new Circle(new Point3d(corner.Item1 * inside.X, corner.Item2 * inside.Y, 0d), radius), new Interval(at * turn, (at + 1) * turn)));
        PolyCurve outline = new();
        quarters.Zip(quarters.Tail.Add(quarters[0])).Iter(pair => {
            _ = outline.Append(pair.First);
            Line side = new(pair.First.EndPoint, pair.Second.StartPoint);
            _ = Conversions.Present(side.Length > Rhino.RhinoMath.ZeroTolerance, side).Iter(line => _ = outline.Append(line));
        });
        bool closed = outline.IsClosed;
        _ = Conversions.Present(!closed, outline).Iter(static rejected => rejected.Dispose());
        return Conversions.Present<Curve>(closed, outline);
    }
}
