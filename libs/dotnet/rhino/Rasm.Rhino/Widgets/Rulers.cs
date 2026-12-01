using Rhino.DocObjects;

namespace Rasm.Rhino.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Rulers {
    public static Widget Along(Parameter<double> value, Rail rail, Seq<Graduation> graduations) => Ruled(Handles.Grip(new Motion.Along(value, rail)), rail, graduations);

    public static Widget Dial(Parameter<double> angle, Plane plane, double radius, DimensionStyle.AngleDisplayFormat display) =>
        new Rail(new ArcCurve(new Circle(plane, radius)), 0d, Math.Tau) switch {
            var rail => Handles.Grip(new Motion.Along(angle, rail)) switch {
                var grip =>
                    Ruled(grip, rail, Graduations.Angular(display))
                    + new Part(new Primitive.Sector(plane, 0d, 0.35d * radius, 0d, angle)) { Role = WidgetRole.Sweep, Group = Some(grip) }
                    + new Part(new Primitive.Path(plane.Origin, plane.PointAt(radius, 0d)), new Primitive.Path(plane.Origin, Place.Polar(plane, radius, angle))) {
                        Role = WidgetRole.Guide, Group = Some(grip),
                    },
            },
        };

    private static Widget Ruled(Part grip, Rail rail, Seq<Graduation> graduations) =>
        Handles.Engaged(grip) switch {
            var engaged =>
                new Part(new Primitive.Ruler(rail, graduations) { Labeled = false }) {
                    Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(1d - engaged), Style = new WidgetStyle { Opacity = Some<Scalar>(0.3d) },
                }
                + new Part(new Primitive.Ruler(rail, graduations)) { Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(engaged) }
                + Handles.Ring(grip),
        };
}
