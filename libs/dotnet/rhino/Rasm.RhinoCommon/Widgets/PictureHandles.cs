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
        public Handle Point(Bound<UnitPoint> at) => Handles.Of(sheet.Dragged(at, Axes.XY));

        public Handle Point(Bound<Vector2> at) => Handles.Of(sheet.Dragged(at, Axes.XY) with { Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(sheet.Plane)) } });

        public Widget Line(Bound<UnitLine> line)
            => new WidgetPart(new Primitive.Path(sheet.Placed(line, 0), sheet.Placed(line, 2))) { Role = WidgetRole.Line }
                + Handles.Of(sheet.Dragged(Ended(line, nameof(UnitLine.From), static held => held.From, static (held, from) => held with { From = from }), Axes.XY))
                + Handles.Of(sheet.Dragged(Ended(line, nameof(UnitLine.To), static held => held.To, static (held, to) => held with { To = to }), Axes.XY));

        public Widget Area(Bound<UnitRect> area)
            => new WidgetPart(new Primitive.Path(sheet.Placed(area, 0), new ScalarPoint(sheet.Placed(area, 2).X, sheet.Placed(area, 0).Y, sheet.Placed(area, 0).Z),
                    sheet.Placed(area, 2), new ScalarPoint(sheet.Placed(area, 0).X, sheet.Placed(area, 2).Y, sheet.Placed(area, 2).Z)) { Closed = true }) { Role = WidgetRole.Line }
                + Handles.Of(sheet.Dragged(Ended(area, nameof(UnitRect.Low), static held => held.Low, static (held, low) => held with { Low = low }), Axes.XY))
                + Handles.Of(sheet.Dragged(Ended(area, nameof(UnitRect.High), static held => held.High, static (held, high) => held with { High = high }), Axes.XY));

        public Widget Each(Seq<Bound> values)
            => values.Fold(Widget.Empty, (widget, value) => widget + value switch {
                Bound<UnitPoint> at => sheet.Point(at),
                Bound<Vector2> share => sheet.Point(share),
                Bound<UnitLine> line => sheet.Line(line),
                Bound<UnitRect> area => sheet.Area(area),
                _ => Widget.Empty,
            });

        private Drag Dragged(Bound at, Axes axes)
            => new(new Motion.Translate(at, sheet.Plane, axes) { Spans = [(sheet.X.T0, sheet.X.T1), (sheet.Y.T1, sheet.Y.T0)] }) {
                Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(sheet.Plane)) },
                SnapPoints = s_thirds.Bind(x => s_thirds.Map(y => sheet.Plane.PointAt(sheet.X.ParameterAt(x), sheet.Y.ParameterAt(1d - y)))).Strict(),
            };

        private ScalarPoint Placed(Bound bound, int first)
            => ScalarPoint.On(sheet.Plane, sheet.X.T0 + bound.Number(first) * sheet.X.Length, sheet.Y.T1 - bound.Number(first + 1) * sheet.Y.Length);
    }

    private static Bound<UnitPoint> Ended<T>(Bound<T> bound, string member, Func<T, UnitPoint> read, Func<T, UnitPoint, T> write) where T : notnull
        => new(new Key.Named(member).Under(bound.Key), bound.Name, bound.Value.Map(read), edit => bound.Edited(edit.In<T>(held => Some(read(held)), (held, point) => write(held, point)))) {
            Settable = bound.Settable, Mixed = bound.Mixed, Refused = bound.Refused, Format = bound.Format, Help = bound.Help,
        };
}
