using System.Numerics;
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
            => new WidgetPart(new Primitive.Path(sheet.Placed(line, 0), sheet.Placed(line, 2))) { Role = WidgetRole.Line }
                + Handles.Of(sheet.Dragged(line.Part(new Key.Named(nameof(UnitLine.From)), static held => held.From, static (held, from) => held with { From = from })))
                + Handles.Of(sheet.Dragged(line.Part(new Key.Named(nameof(UnitLine.To)), static held => held.To, static (held, to) => held with { To = to })));

        public Widget Area(Bound<UnitRect> area) {
            (ScalarPoint low, ScalarPoint high) = (sheet.Placed(area, 0), sheet.Placed(area, 2));
            return new WidgetPart(new Primitive.Path(low, new ScalarPoint(high.X, low.Y, low.Z), high, new ScalarPoint(low.X, high.Y, high.Z)) { Closed = true }) {
                Role = WidgetRole.Line,
            }
                + Handles.Of(sheet.Dragged(area.Part(new Key.Named(nameof(UnitRect.Low)), static held => held.Low, static (held, low) => held with { Low = low })))
                + Handles.Of(sheet.Dragged(area.Part(new Key.Named(nameof(UnitRect.High)), static held => held.High, static (held, high) => held with { High = high })));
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

        private ScalarPoint Placed(Bound bound, int first)
            => ScalarPoint.On(sheet.Plane, sheet.X.T0 + bound.Number(first) * sheet.X.Length, sheet.Y.T1 - bound.Number(first + 1) * sheet.Y.Length);
    }
}
