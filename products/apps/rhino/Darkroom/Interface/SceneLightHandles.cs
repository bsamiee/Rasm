using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Darkroom.Interface;

internal sealed record SceneLightHandles(DarkroomState Room, LightState Lamp, Plane View) {
    internal static Widget Of(DarkroomState room)
        => (from lamp in SceneLighting.Focused(room)
            from viewport in Optional(room.Document.Views.ActiveView?.ActiveViewport)
            where lamp.Editable && SceneLighting.CanEdit(room) && lamp.Spec.Shape.Center.IsSome
            from plane in Conversions.Present(viewport.GetCameraFrame(out Plane view) && view.IsValid, view)
            select new SceneLightHandles(room, lamp, plane).Drawn()).IfNone(Widget.Empty);

    private Widget Drawn() {
        Point3d origin = Lamp.Spec.Shape.Center.IfNone(Point3d.Unset);
        return new Widget(Grip(origin, "Move", SceneLighting.Move, GripUserInterfaceObjectShape.Square))
            + Lamp.Spec.Shape switch {
                LightShape.PointLight { Radius: var pointRadius } => Sphere(origin, pointRadius),
                LightShape.SpotLight spot => Beam(origin, spot.Direction) + Spot(spot) + Sphere(origin, spot.Radius),
                LightShape.DirectionalLight sun => Beam(origin, sun.Direction),
                LightShape.RectangularLight area => Area(area.Location, area.Length, area.Width) + Beam(origin,
                    area.Direction.IsZero ? area.Direction : area.Direction / area.Direction.Length * double.Max(area.Length.Length, area.Width.Length)),
                LightShape.LinearLight line => Linear(line),
                LightShape.AmbientLight => Widget.Empty,
            };
    }

    private Widget Beam(Point3d from, Vector3d direction)
        => direction.IsValid && direction.Length > Room.Document.ModelAbsoluteTolerance
            ? new Widget(new WidgetPart(new Primitive.Path(from, from + direction) { End = DimensionStyle.ArrowType.OpenArrow }) { Role = WidgetRole.Axis },
                Grip(from + direction, "Aim", SceneLighting.Aim, GripUserInterfaceObjectShape.Triangle))
            : Widget.Empty;

    private Widget Spot(LightShape.SpotLight spot) {
        double reach = spot.Direction.Length;
        double angle = spot.Angle.Radians.ToDouble();
        Plane frame = new(spot.Location, spot.Direction);
        return frame.IsValid && reach > Room.Document.ModelAbsoluteTolerance && angle > 0d && angle <= double.Pi / 2d
            ? Rim(angle, frame.XAxis, "Cone", hotspot: false)
                + Rim(angle * spot.HotSpot, frame.YAxis, "HotSpot", hotspot: true)
            : Widget.Empty;

        Widget Rim(double halfAngle, Vector3d across, string key, bool hotspot) {
            (double flatten, double down) = double.SinCos(halfAngle);
            double radius = reach * flatten;
            Point3d at = frame.Origin + frame.ZAxis * (reach * down);
            Point3d rim = at + across * radius;
            return new Widget([
                .. radius > Room.Document.ModelAbsoluteTolerance ? Seq(
                    new WidgetPart(new Primitive.Sector(frame with { Origin = at }, radius, 0d, double.Tau)) { Role = WidgetRole.Guide },
                    new WidgetPart(new Primitive.Path(frame.Origin, rim)) { Role = WidgetRole.Guide }) : [],
                Grip(rim, key, (shape, tolerance) => Opening(shape, frame, across, tolerance, hotspot),
                    GripUserInterfaceObjectShape.Circle),
            ]);
        }
    }

    private Widget Sphere(Point3d origin, double radius)
        => radius > Room.Document.ModelAbsoluteTolerance
            ? new Widget(new WidgetPart(new Primitive.Sector(View with { Origin = origin }, radius, 0d, double.Tau)) { Role = WidgetRole.Guide },
                Grip(origin + View.XAxis * radius, "Radius", (shape, _) => Radial(shape, View with { Origin = origin }),
                    GripUserInterfaceObjectShape.Circle))
            : Widget.Empty;

    private Widget Area(Point3d corner, Vector3d length, Vector3d width) {
        Point3d center = corner + (length + width) / 2d;
        return new Widget(new WidgetPart(new Primitive.Path(corner, corner + length, corner + length + width, corner + width) { Closed = true }) {
            Role = WidgetRole.Axis,
        }, Grip(center + length / 2d, "Length", Resize, GripUserInterfaceObjectShape.Circle),
            Grip(center + width / 2d, "Width", (shape, tolerance) => Resize(shape, tolerance, length: false), GripUserInterfaceObjectShape.Circle));
    }

    private Widget Linear(LightShape.LinearLight line) {
        Point3d center = line.Location + line.Length / 2d;
        return new Widget(new WidgetPart(
                new Primitive.Path(line.Location, line.Location + line.Length),
                new Primitive.Path(center, center + line.Width / 2d)) { Role = WidgetRole.Axis },
            Grip(line.Location + line.Length, "Length", Resize, GripUserInterfaceObjectShape.Circle),
            Grip(center + line.Width / 2d, "Width", (shape, tolerance) => Resize(shape, tolerance, length: false), GripUserInterfaceObjectShape.Circle));
    }

    private WidgetPart Grip(Point3d point, string key, Func<LightShape, double, Option<LightPlacement>> plan, GripUserInterfaceObjectShape shape) {
        string label = SceneLighting.Word(LocalText.Culture, key);
        System.Drawing.Color color = SceneLighting.Hue(Lamp);
        WidgetPaint tint = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, color.R, color.G, color.B))
            .With(new ColorModifier.Legible(new ThemeKey.Ground(), 3d));
        return WidgetPart.Anchored(point) with {
            Primitives = [new Primitive.Grip(ScalarPoint.Origin) { Marker = Some(shape) }],
            Role = WidgetRole.Handle,
            Input = new PartInput.Press(new StateEdit((_, _) => SceneLighting.Edit(Room, Lamp, key, plan))) {
                Key = new Key.Named(key).Under(DarkroomInterface.KeyOf(Lamp.Id)),
            },
            Style = new WidgetStyle {
                Stroke = Some(tint), PickboxRadius = 9d, OccludedOpacity = 0.9d,
                Opacity = Some<Scalar>(Lamp.Spec.Enabled ? 1d : 0.62d),
            },
            Tooltip = Some(label),
        };
    }

    private Option<LightPlacement> Opening(LightShape shape, Plane frame, Vector3d across, double tolerance, bool hotspot)
        => shape is LightShape.SpotLight spot && spot.Direction.Length > tolerance
            ? new LightPlacement(frame.Origin, point => Aperture(spot, frame, across, hotspot, point, tolerance)) {
                Guide = Constrained(new GuideConstraint.OnPlane(new Plane(frame.Origin, frame.ZAxis, across)), radial: true),
                Readout = next => next is LightShape.SpotLight sized ? hotspot
                    ? RhinoQuantities.Of(Room.Document).Write(Scale.Percent.Notation, sized.HotSpot)
                    : RhinoQuantities.Of(Room.Document).Write(Scale.Angle.Notation, 2d * sized.Angle.Radians.ToDouble()) : None,
            }
            : None;

    private static Fin<LightShape> Aperture(LightShape.SpotLight spot, Plane frame, Vector3d across, bool hotspot, Point3d point, double tolerance) {
        Vector3d direction = point - frame.Origin;
        double along = direction * frame.ZAxis;
        double radius = double.Abs(direction * across);
        double angle = double.Atan2(radius, double.Max(0d, along));
        return Fault.Unless(point.IsValid && direction.Length > tolerance && (hotspot || angle > 0d), RhinoReason.Invalid, point)
            .Map<LightShape>(_ => hotspot
                ? spot with { HotSpot = double.Clamp(angle / spot.Angle.Radians.ToDouble(), 0d, 1d) }
                : spot with { Angle = UnitsNet.Angle.FromRadians(Quantities.Exact(angle)) });
    }

    private Option<LightPlacement> Radial(LightShape shape, Plane plane)
        => (shape is LightShape.PointLight or LightShape.SpotLight) && plane.IsValid
            ? new LightPlacement(plane.Origin, point => Fault.Unless(point.IsValid, RhinoReason.Invalid, point)
                .Map(_ => WithRadius(shape, point.DistanceTo(plane.Origin)))) {
                Guide = Constrained(new GuideConstraint.OnPlane(plane), radial: true),
                Readout = next => next switch {
                    LightShape.PointLight point => Distance(point.Radius),
                    LightShape.SpotLight spot => Distance(spot.Radius),
                    LightShape.DirectionalLight or LightShape.LinearLight or LightShape.RectangularLight or LightShape.AmbientLight => None,
                },
            }
            : None;

    private static LightShape WithRadius(LightShape shape, double radius) => shape switch {
        LightShape.PointLight point => point with { Radius = radius },
        LightShape.SpotLight spot => spot with { Radius = radius },
        LightShape.DirectionalLight or LightShape.LinearLight or LightShape.RectangularLight or LightShape.AmbientLight => shape,
    };

    private Option<LightPlacement> Resize(LightShape shape, double tolerance) => Resize(shape, tolerance, length: true);

    private Option<LightPlacement> Resize(LightShape shape, double tolerance, bool length)
        => from sides in Sides(shape)
           from center in shape.Center
           let vector = length ? sides.Length : sides.Width
           let size = vector.Length
           where size > tolerance
           let axis = vector / size
           select new LightPlacement(center + vector / 2d, at => Sized(shape, length, 2d * ((at - center) * axis), tolerance)) {
               Guide = Constrained(new GuideConstraint.OnLine(new Line(center, axis)), radial: false),
               Readout = next => Sides(next).Map(sized => Distance((length ? sized.Length : sized.Width).Length)),
           };

    internal static Fin<LightShape> Sized(LightShape shape, bool length, double size, double tolerance)
        => from sides in Sides(shape).ToFin(Fault.Of(RhinoReason.Unavailable, shape.Style))
           let current = length ? sides.Length : sides.Width
           from valid in Fault.Unless(size > tolerance && double.IsFinite(size) && current.Length > tolerance, RhinoReason.Invalid, size)
           let changed = current * (size / current.Length)
           select Resized(shape, length, changed);

    private static LightShape Resized(LightShape shape, bool length, Vector3d size) => (shape, length) switch {
        (LightShape.RectangularLight rect, true) => rect with { Location = rect.Location + (rect.Length - size) / 2d, Length = size },
        (LightShape.RectangularLight rect, false) => rect with { Location = rect.Location + (rect.Width - size) / 2d, Width = size },
        (LightShape.LinearLight line, true) => line with { Location = line.Location + (line.Length - size) / 2d, Length = size },
        (LightShape.LinearLight line, false) => line with { Width = size },
        (LightShape.PointLight or LightShape.SpotLight or LightShape.DirectionalLight or LightShape.AmbientLight, _) => shape,
    };

    private static Option<(Vector3d Length, Vector3d Width)> Sides(LightShape shape) => shape switch {
        LightShape.RectangularLight rect => (rect.Length, rect.Width),
        LightShape.LinearLight line => (line.Length, line.Width),
        LightShape.PointLight or LightShape.SpotLight or LightShape.DirectionalLight or LightShape.AmbientLight => None,
    };

    private string Distance(double units) => RhinoQuantities.Of(Room.Document, Space.Model, coordinates: true).Write(Scale.Length.Notation, units);

    private static Guide Constrained(GuideConstraint constraint, bool radial)
        => new() { Constraint = Some(constraint), Permits = radial ? GuidePermits.ObjectSnap : GuidePermits.Standard };
}
