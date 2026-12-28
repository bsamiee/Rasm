using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union RecognizedCurve(Line, Polyline, Circle, Arc, Ellipse, RecognizedCurve.Parabolic, RecognizedCurve.Hyperbolic, Plane) {
    public sealed record Parabolic(Point3d Focus, Point3d Start, Point3d End);

    public sealed record Hyperbolic(Point3d Focus1, Point3d Focus2, Point3d Center);

    public static Option<RecognizedCurve> Of(Tolerances tolerances, Curve curve) {
        double tolerance = tolerances.Absolute;
        return curve switch {
            _ when curve.IsShort(tolerance) => None,
            _ when curve.IsLinear(tolerance) => Some<RecognizedCurve>(new Line(curve.PointAtStart, curve.PointAtEnd)),
            _ when curve.TryGetPolyline(out Polyline polygon) => Some<RecognizedCurve>(polygon),
            _ when curve.TryGetCircle(out Circle circle, tolerance) => Some<RecognizedCurve>(circle),
            _ when curve.TryGetArc(out Arc arc, tolerance) => Some<RecognizedCurve>(arc),
            _ when curve.TryGetEllipse(out Ellipse ellipse, tolerance) => Some<RecognizedCurve>(ellipse),
            _ => curve.GetConicSectionType(out Point3d first, out Point3d second, out Point3d center) switch {
                ConicSectionType.Parabola => Some<RecognizedCurve>(new Parabolic(first, curve.PointAtStart, curve.PointAtEnd)),
                ConicSectionType.Hyperbola => Some<RecognizedCurve>(new Hyperbolic(first, second, center)),
                ConicSectionType.Unknown or ConicSectionType.Circle or ConicSectionType.Ellipse => Conversions.Present<RecognizedCurve>(curve.TryGetPlane(out Plane plane, tolerance), plane),
            },
        };
    }

    public Option<IO<Curve>> ToCurve()
        => this switch {
            Line line => Calls.Of<Curve>(() => new LineCurve(line)),
            Polyline polygon => Calls.Of<Curve>(() => new PolylineCurve(polygon)),
            Circle circle => Calls.Of<Curve>(() => new ArcCurve(circle)),
            Arc arc => Calls.Of<Curve>(() => new ArcCurve(arc)),
            Ellipse ellipse => Calls.Of<Curve>(() => NurbsCurve.CreateFromEllipse(ellipse)),
            Parabolic parabola => Calls.Of<Curve>(() => NurbsCurve.CreateParabolaFromFocus(parabola.Focus, parabola.Start, parabola.End)),
            Hyperbolic or Plane or null => None,
        };
}
