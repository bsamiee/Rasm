using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Lens of a camera, stated by the shorter side of its whole picture. A part cut from the picture keeps the lens of the whole")]
public closed record CameraLens {
    public sealed record Parallel([property: Description("Half the shorter side, in the unit of the camera")] double Extent) : CameraLens {
        [Description("Scale along the axes of the camera. A negative Z mirrors the picture, as a reflected ceiling plan does")]
        public Vector3d Scale { get; init; } = new(1d, 1d, 1d);
    }

    public sealed record Perspective([property: Description("Half the angle the shorter side takes in")] double Radians) : CameraLens {
        [Description("Keeps upright lines upright. An aim up or down then shifts the lens and leaves the camera level")]
        public bool TwoPoint { get; init; }
    }

    internal const double HalfFilm = 12d;

    [Description("Focal length on 35 mm film, 24 mm for the shorter side of the whole picture. None for a parallel lens")]
    public Option<UnitsNet.Length> FocalLength
        => this is Perspective { Radians: > 0d and < double.Pi / 2d and var radians } ? Some(UnitsNet.Length.FromMillimeters(HalfFilm / double.Tan(radians))) : None;

    internal Fin<Unit> Valid
        => Fault.Unless(this switch {
            Parallel { Extent: > 0d and < double.PositiveInfinity, Scale: var scale } => scale.IsValid
                && double.Abs(scale.X) > RhinoMath.ZeroTolerance && double.Abs(scale.Y) > RhinoMath.ZeroTolerance && double.Abs(scale.Z) > RhinoMath.ZeroTolerance,
            Perspective { Radians: > 0d and < double.Pi / 2d } => true,
            Parallel or Perspective => false,
        }, RhinoReason.OutOfRange, this);

    // --- [SIZE]

    internal double Size
        => this switch {
            Parallel lens => lens.Extent,
            Perspective lens => lens.Radians,
        };

    internal double HalfAt(double distance)
        => this switch {
            Parallel lens => lens.Extent,
            Perspective lens => distance * double.Tan(lens.Radians),
        };

    internal CameraLens Framing(FrustumWindow window)
        => this switch {
            Parallel lens => lens with { Extent = window.ShorterHalf },
            Perspective lens => lens with { Radians = double.Atan2(window.ShorterHalf, window.Near) },
        };

    internal bool Alike(CameraLens other)
        => (this, other) switch {
            (Parallel lens, Parallel held) => lens.Scale == held.Scale,
            (Perspective lens, Perspective held) => lens.TwoPoint == held.TwoPoint,
            (Parallel, Perspective) or (Perspective, Parallel) => false,
        };

    // --- [PROJECTION]

    internal static CameraLens Of(ViewportInfo camera, FrustumWindow window)
        => (camera.IsParallelProjection && camera.GetViewScale() is [var x, var y, var z]
            ? (CameraLens)new Parallel(0d) { Scale = new Vector3d(x, y, z) }
            : new Perspective(0d) { TwoPoint = camera.IsTwoPointPerspectiveProjection || (camera.IsCameraUpLocked && !camera.IsFrustumTopBottomSymmetric) }).Framing(window);

    internal Fin<Unit> Project(ViewportInfo camera, double distance, Vector3d up)
        => this switch {
            Parallel { Scale: var scale } =>
                from changed in Fault.Unless(camera.ChangeToParallelProjection(symmetricFrustum: true), RhinoReason.Declined, this)
                from scaled in Try.lift(() => camera.SetViewScale(scale.X, scale.Y, scale.Z)).Run()
                select scaled,
            Perspective { TwoPoint: true } => Fault.Unless(camera.ChangeToTwoPointPerspectiveProjection(distance, up, camera.Camera35mmLensLength), RhinoReason.Declined, this),
            Perspective => Fault.Unless(camera.ChangeToPerspectiveProjection(distance, symmetricFrustum: true, camera.Camera35mmLensLength), RhinoReason.Declined, this),
        };
}

public enum CameraMeasureAxis { Horizontal, Vertical, Diagonal }

[Description("A number a person states a lens by")]
public closed record CameraMeasure {
    [Description("Angle taken in, in radians")]
    public sealed record FieldOfView(CameraMeasureAxis Axis) : CameraMeasure;

    [Description("Length taken in at the distance of the target")]
    public sealed record Extent(CameraMeasureAxis Axis, LengthUnit Unit) : CameraMeasure;

    [Description("Millimeters, as Rhino states them for 35 mm film, or on a sensor of this size with the picture fitted inside")]
    public sealed record FocalLength(Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Sensor = default) : CameraMeasure;

    [Description("None where a lens has no such measure, as the angle of a parallel one")]
    public Option<double> Of(CameraView camera) {
        FrustumWindow window = camera.Window;
        return ((this, camera.Lens) switch {
            (Extent extent, _) => Some(Across(camera.Sheet, extent.Axis) * LengthUnit.Scale(camera.Unit, extent.Unit)),
            (FieldOfView or FocalLength, CameraLens.Parallel) => None,
            (FieldOfView field, CameraLens.Perspective) => Some(Field(window, field.Axis)),
            (FocalLength focal, CameraLens.Perspective lens) => Some(window.Near * focal.Sensor.Match(
                Some: sensor => double.Min(sensor.Width.Millimeters.ToDouble() / window.Width, sensor.Height.Millimeters.ToDouble() / window.Height),
                None: () => CameraLens.HalfFilm / window.Reach(acrossAlone: lens.TwoPoint))),
        }).Filter(static value => value is > 0d and < double.PositiveInfinity);
    }

    private static double Across(Rectangle3d sheet, CameraMeasureAxis axis)
        => axis switch {
            CameraMeasureAxis.Horizontal => double.Abs(sheet.Width),
            CameraMeasureAxis.Vertical => double.Abs(sheet.Height),
            CameraMeasureAxis.Diagonal => double.Hypot(sheet.Width, sheet.Height),
        };

    private static double Field(FrustumWindow window, CameraMeasureAxis axis) {
        return axis switch {
            CameraMeasureAxis.Horizontal => double.Atan2(window.Right, window.Near) - double.Atan2(window.Left, window.Near),
            CameraMeasureAxis.Vertical => double.Atan2(window.Top, window.Near) - double.Atan2(window.Bottom, window.Near),
            CameraMeasureAxis.Diagonal => double.Max(Angle(window.Left, window.Bottom, window.Right, window.Top), Angle(window.Left, window.Top, window.Right, window.Bottom)),
        };

        double Angle(double left, double low, double right, double high) => Vector3d.VectorAngle(new Vector3d(left, low, window.Near), new Vector3d(right, high, window.Near));
    }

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
}

[Description("How much a camera takes in, stated by one of its measures")]
public sealed record CameraFraming(CameraMeasure Measure, double Value) {
    public Fin<CameraView> Apply(CameraView camera)
        => from held in Measure.Of(camera).ToFin(Fault.Of(RhinoReason.Unsupported, Measure))
           from valid in Fault.Unless(Value is > 0d and < double.PositiveInfinity && (Measure is not CameraMeasure.FieldOfView || Value < double.Pi), RhinoReason.OutOfRange, Value)
           from framed in camera.Reframed(Measure switch {
               CameraMeasure.FieldOfView field => camera.Window.Expanded(CameraMeasure.Scale(camera.Window, field.Axis, Value)),
               CameraMeasure.Extent => camera.Window.Expanded(Value / held),
               CameraMeasure.FocalLength => camera.Window.Scaled(held / Value),
           })
           select framed;
}
