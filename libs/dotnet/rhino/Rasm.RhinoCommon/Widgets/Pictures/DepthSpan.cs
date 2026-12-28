using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino;
using UnitsNet;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DepthSpan(CameraView Camera, Bound<(Length Near, Length Far)> Span) {
    public required (string Near, string Far) Names { get; init; }
    public required Func<Length, bool, string> Label { get; init; }
    public Option<Length> Farthest { get; init; }

    private LengthUnit Unit => Camera.Unit;

    public static implicit operator Widget(DepthSpan span) => span.Drawn();

    private Widget Drawn() {
        double meter = Quantities.As(Length.FromMeters(1d), Unit);
        double reached = Span.Value.Map(pair => Quantities.As(pair.Near > pair.Far ? pair.Near : pair.Far, Unit)).Filter(double.IsFinite).IfNone(0d);
        double most = double.Max(reached + meter, Farthest.Map(far => Quantities.As(far, Unit)).IfNone(Camera.Window.Far));
        return Monoid.combine((Span.Value.Exists(static pair => pair.Near != pair.Far) ? Seq(true, false) : Seq(true)).Map(near => (Widget)Edge(near, most)));
    }

    private Handle Edge(bool near, double most) {
        Plane eye = Camera.Pose.Frame;
        Rectangle3d sheet = Camera.Sheet;
        Bound<Length> distance = Span.Focused(pair => Optional(near ? pair.Near : pair.Far).Filter(static at => double.IsFinite(at.Meters.ToDouble())),
            (pair, value) => near ? (value, pair.Far) : (pair.Near, value)) with {
            Key = new Key.Named(near ? nameof(Names.Near) : nameof(Names.Far)).Under(Span.Key),
            Name = near ? Names.Near : Names.Far,
            Domain = new Domain<Length>.Measured(Scale.Length.Within(0d, Quantities.From(most, Unit).Meters.ToDouble())),
        };
        double at = distance.Value.Map(length => Quantities.As(length, Unit)).IfNone(0d);
        Vector3d sight = -eye.ZAxis;
        Vector3d along = new(sight.X, sight.Y, 0d);
        Vector3d vertical = sheet.Plane.YAxis;
        bool floor = !along.IsTiny() && double.Abs(vertical.Z) > RhinoMath.ZeroTolerance && Camera.TargetDepth > 0d;
        Point3d origin = new(eye.Origin.X, eye.Origin.Y, 0d);
        double depth = Vector3d.Multiply(origin - eye.Origin, sight);
        double scale = floor ? along.Length : 1d;
        Bound<double> traveled = distance.Focused(length => Some(Traveled(Quantities.As(length, Unit))),
            (_, moved) => Quantities.From(floor ? moved * scale + depth : moved, Unit)) with {
            Domain = new Domain<double>.Measured(Scale.Free.Within(Traveled(0d), Traveled(most))),
        };
        Point3d left = floor ? OnFloor(0d) : sheet.PointAt(0.22d, 0.2d);
        Point3d right = floor ? OnFloor(1d) : sheet.PointAt(0.78d, 0.2d);
        Handle handle = floor ? Handles.Along(traveled, new Ray3d(origin, along / scale)) : Handles.Along(traveled, new LineCurve(left, right));
        return handle with {
            Grip = handle.Grip with { Readout = Some<Readout>(Label(Quantities.From(at, Unit), near)) },
            Beside = [
                new WidgetPart(new Primitive.Path(left, right)) {
                    Role = WidgetRole.Line,
                    Style = new WidgetStyle { Width = Some<Scalar>(4d), Cover = 1.5d },
                },
            ],
        };

        double Traveled(double value) => floor ? (value - depth) / scale : value;

        Point3d OnFloor(double edge) {
            Point3d point = sheet.PointAt(edge, 0.5d);
            Point3d section = Camera.Pose.Lens is CameraLens.Parallel ? point + sight * (at - Camera.TargetDepth)
                : eye.Origin + (point - eye.Origin) * (at / Camera.TargetDepth);
            return section - vertical * (section.Z / vertical.Z);
        }
    }
}
