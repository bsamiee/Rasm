using Rasm.RhinoCommon.Documents;
using Rhino;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CameraMeasureAxis {
    Horizontal,
    Vertical,
    Diagonal,
}

public closed record CameraMeasure {
    public sealed record FieldOfView(CameraMeasureAxis Axis) : CameraMeasure;
    public sealed record Extent(CameraMeasureAxis Axis, LengthUnit Unit) : CameraMeasure;
    public sealed record FocalLength(Option<UnitsNet.Length> SensorWidth = default) : CameraMeasure;

    public bool Fits(CameraView camera) => this is Extent || camera.Pose.Lens is not CameraLens.Parallel;

    public Option<double> Of(CameraView camera)
        => Fits(camera) ? this switch {
            FieldOfView field => Some(Field(camera.Window, field.Axis)),
            Extent extent => Some(Width(camera, extent.Axis) * LengthUnit.Scale(camera.Unit, extent.Unit)),
            FocalLength { SensorWidth.IsSome: false } => camera.EquivalentFocalLength.Map(static length => length.Millimeters.ToDouble()),
            FocalLength focal => focal.SensorWidth.Map(sensor => sensor.Millimeters.ToDouble() * camera.Window.Near / camera.Window.Width),
        } : None;

    internal static double Field(FrustumWindow window, CameraMeasureAxis axis)
        => axis switch {
            CameraMeasureAxis.Horizontal => double.Atan2(window.Right, window.Near) - double.Atan2(window.Left, window.Near),
            CameraMeasureAxis.Vertical => double.Atan2(window.Top, window.Near) - double.Atan2(window.Bottom, window.Near),
            CameraMeasureAxis.Diagonal => double.Max(Angle(window.Left, window.Bottom, window.Right, window.Top, window.Near),
                Angle(window.Left, window.Top, window.Right, window.Bottom, window.Near)),
        };

    internal static double Scale(FrustumWindow window, CameraMeasureAxis axis, double radians) {
        (double sine, double cosine) = double.SinCos(radians);
        return axis switch {
            CameraMeasureAxis.Horizontal => Ratio(new Vector3d(window.CenterX, 0d, window.Near), Vector3d.XAxis, window.Width),
            CameraMeasureAxis.Vertical => Ratio(new Vector3d(0d, window.CenterY, window.Near), Vector3d.YAxis, window.Height),
            CameraMeasureAxis.Diagonal => double.Min(Diagonal(1d), Diagonal(-1d)),
        };

        double Diagonal(double sign) {
            double extent = double.Hypot(window.Width, window.Height);
            return Ratio(new Vector3d(window.CenterX, window.CenterY, window.Near),
                new Vector3d(window.Width / extent, sign * window.Height / extent, 0d), extent);
        }

        double Ratio(Vector3d center, Vector3d direction, double extent) {
            double perpendicular = Vector3d.CrossProduct(center, direction).Length;
            double adjacent = perpendicular * cosine;
            double opposite = center.Length * sine;
            double total = double.Hypot(adjacent, opposite);
            double radius = adjacent >= 0d ? center.SquareLength * sine / (total + adjacent) : (total - adjacent) / sine;
            return 2d * radius / extent;
        }
    }

    private static double Angle(double left, double bottom, double right, double top, double near)
        => Vector3d.VectorAngle(new Vector3d(left, bottom, near), new Vector3d(right, top, near));

    internal static double Width(CameraView camera, CameraMeasureAxis axis)
        => axis switch {
            CameraMeasureAxis.Horizontal => camera.HorizontalWidth,
            CameraMeasureAxis.Vertical => camera.HorizontalWidth / camera.Window.Aspect,
            CameraMeasureAxis.Diagonal => double.Hypot(camera.HorizontalWidth, camera.HorizontalWidth / camera.Window.Aspect),
        };
}

public sealed record CameraFraming(CameraMeasure Measure, double Value) {
    public bool Fits(CameraView camera) => Measure.Fits(camera);

    public Fin<CameraView> Apply(CameraView camera)
        => Fault.Unless(Fits(camera), RhinoReason.Unsupported, Measure).Bind(_ => Measure switch {
            CameraMeasure.FieldOfView field => camera.WithFieldOfView(field.Axis, Value),
            CameraMeasure.Extent extent => camera.WithProjectionWidth(
                Value * LengthUnit.Scale(extent.Unit, camera.Unit) * camera.Window.Width / CameraMeasure.Width(camera, extent.Axis)),
            CameraMeasure.FocalLength { SensorWidth.IsSome: false } => camera.WithEquivalentFocalLength(UnitsNet.Length.FromMillimeters(Value)),
            CameraMeasure.FocalLength focal => focal.SensorWidth.ToFin(Fault.Of(RhinoReason.Missing, Measure)).Bind(sensor =>
                camera.WithProjectionWidth(sensor.Millimeters.ToDouble() * camera.Window.Near / Value)),
        });
}
