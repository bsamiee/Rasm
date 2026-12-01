using Rhino.DocObjects;

namespace Rasm.Rhino.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Dimensions {
    public static Widget Radius(Parameter<double> radius, Plane plane) =>
        new Part(new Primitive.Path(plane.Origin, Place.On(plane, radius, 0d)) { Start = DimensionStyle.ArrowType.Dot, End = DimensionStyle.ArrowType.SolidTriangle }) {
            Role = WidgetRole.Line, Readout = Some<Reading>(radius),
        }
        + Handles.Slide(radius, plane);

    public static Widget Distance(Parameter<double> length, Plane along) =>
        new Part(new Primitive.Path(along.Origin, Place.On(along, length, 0d)) { Start = DimensionStyle.ArrowType.SolidTriangle, End = DimensionStyle.ArrowType.SolidTriangle }) {
            Role = WidgetRole.Line, Readout = Some<Reading>(length),
        }
        + Handles.Slide(length, along);
}
