using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LightHandles {

    // --- [OUTLINES]

    public static Widget Outline(LightShape shape, Plane facing)
        => new(shape switch {
            LightShape.PointLight point => Globe(point.Location, point.Radius, facing),
            LightShape.SpotLight spot => Beam(spot) + Globe(spot.Location, spot.Radius, facing) + Cone(spot, 1d) + Cone(spot, spot.HotSpot),
            LightShape.DirectionalLight directional => Beam(directional),
            LightShape.RectangularLight area => Beam(area).Add(Drawn(WidgetRole.Axis, new Primitive.Path(
                area.Location, area.Location + area.Length, area.Location + area.Length + area.Width, area.Location + area.Width) { Closed = true })),
            LightShape.LinearLight line => [
                Drawn(WidgetRole.Axis, new Primitive.Path(line.Location, line.Location + line.Length)),
                Drawn(WidgetRole.Axis, new Primitive.Path(line.Location + line.Length / 2d, line.Location + (line.Length + line.Width) / 2d)),
            ],
            LightShape.AmbientLight => [],
        });

    private static WidgetPart Drawn(WidgetRole role, Primitive primitive) => new(primitive) { Role = role };

    private static Seq<WidgetPart> Beam(LightShape shape)
        => shape.Aim.Map(static aim => Drawn(WidgetRole.Axis,
            new Primitive.Path(aim.Origin, aim.Origin + aim.Direction) { End = DimensionStyle.ArrowType.OpenArrow })).ToSeq();

    private static Seq<WidgetPart> Globe(Point3d center, double radius, Plane facing)
        => radius > 0d ? [Drawn(WidgetRole.Guide, new Primitive.Sector(facing with { Origin = center }, radius, 0d, double.Tau))] : [];

    private static Seq<WidgetPart> Cone(LightShape.SpotLight spot, double share) {
        Plane axis = new(spot.Location, spot.Direction);
        double angle = share * spot.Angle.Radians.ToDouble();
        double slant = Slant(spot, share);
        return axis.IsValid && angle > 0d
            ? [Drawn(WidgetRole.Guide, new Primitive.Sector(axis with { Origin = axis.PointAt(0d, 0d, slant * double.Cos(angle)) }, slant * double.Sin(angle), 0d, double.Tau))]
            : [];
    }

    private static double Slant(LightShape.SpotLight spot, double share)
        => spot.Direction.Length / double.Max(double.Cos(share * spot.Angle.Radians.ToDouble()), 0.02d);

    // --- [HANDLES]

    public static Widget Of(WidgetState<LightState> light, Plane facing) {
        LightShape shape = light.Value.Spec.Shape;
        double least = light.Units.Tolerances.Absolute;
        return shape.Center.Map(center => Outline(shape, facing)
            + Grip(LightProperties.Position, GripUserInterfaceObjectShape.Square, static at => Handles.Of(
                new Drag(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ)) { Guide = new Guide { Elevator = ElevatorMode.FromPlane } }))
            + (shape.Aim.Exists(aim => aim.Direction.Length > least)
                ? Grip(LightProperties.Target, GripUserInterfaceObjectShape.Triangle, static at => Handles.Point(at)) : Widget.Empty)
            + (light.Of(LightProperties.Radius).Value.Exists(radius => radius > least)
                ? Rounded(LightProperties.Radius, radius => Handles.Of(new Motion.Translate(radius, facing with { Origin = center }, Axes.X))) : Widget.Empty)
            + shape.Sides.Map(sides => Edge(LightProperties.Length, center, sides.Length) + Edge(LightProperties.Width, center, sides.Width)).IfNone(Widget.Empty)
            + (shape is LightShape.SpotLight spot ? Rims(spot) : Widget.Empty)).IfNone(Widget.Empty);

        Widget Edge(Property<LightState, double> side, Point3d center, Vector3d along)
            => along.Length > least ? Rounded(side, length => Handles.Along(length, new Ray3d(center, along), 0.5d)) : Widget.Empty;

        Widget Rims(LightShape.SpotLight spot) {
            Plane axis = new(spot.Location, spot.Direction);
            return axis.IsValid && spot.Direction.Length > least
                ? Rim(LightProperties.BeamAngle, axis.XAxis, 1d, double.Pi / 2d, double.Pi)
                    + Rim(LightProperties.HotSpot, axis.YAxis, spot.HotSpot, spot.Angle.Radians.ToDouble(), 1d)
                : Widget.Empty;

            Widget Rim(Property<LightState, double> property, Vector3d across, double share, double sweep, double most)
                => Rounded(property, value => Handles.Along(value,
                    Rail.Along(new Arc(new Plane(spot.Location, axis.ZAxis, across), Slant(spot, share), sweep)) with { To = most }));
        }

        Widget Rounded(Property<LightState, double> property, Func<Bound<double>, Handle> placed) => Grip(property, GripUserInterfaceObjectShape.Circle, placed);

        Widget Grip<T>(Property<LightState, T> property, GripUserInterfaceObjectShape marker, Func<Bound<T>, Handle> placed) where T : notnull {
            Bound<T> bound = light.Of(property);
            return placed(bound).Gripped(grip => grip with {
                Primitives = [new Primitive.Grip(ScalarPoint.Origin) { Marker = Some(marker) }],
                Tooltip = Some(bound.Name),
                Style = grip.Style with {
                    Stroke = Some<WidgetPaint>(new ColorBinding.Set(light.Value.Spec.Color.Light).With(new ColorModifier.Legible(new ThemeKey.Ground(), 3d))),
                    PickboxRadius = 9d,
                    OccludedOpacity = 0.9d,
                    Opacity = Some<Scalar>(light.Value.Spec.Enabled ? 1d : 0.62d),
                },
            });
        }
    }
}
