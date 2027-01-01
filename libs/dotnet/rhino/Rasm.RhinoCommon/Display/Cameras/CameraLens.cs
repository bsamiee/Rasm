using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CameraLens {
    public sealed record Parallel(double Extent) : CameraLens {
        public Vector3d Scale { get; init; } = new(1d, 1d, 1d);
    }

    public sealed record Perspective(double Radians) : CameraLens {
        public bool TwoPoint { get; init; }
    }

    internal const double HalfFilm = 12d;

    public Option<UnitsNet.Length> FocalLength
        => this is Perspective { Radians: > 0d and < double.Pi / 2d and var radians } ? Some(UnitsNet.Length.FromMillimeters(HalfFilm / double.Tan(radians))) : None;

    internal Fin<Unit> Valid
        => Fault.Unless(this switch {
            Parallel { Extent: > 0d and < double.PositiveInfinity, Scale: var scale } => scale.IsValid
                && double.Abs(scale.X) > RhinoMath.ZeroTolerance && double.Abs(scale.Y) > RhinoMath.ZeroTolerance && double.Abs(scale.Z) > RhinoMath.ZeroTolerance,
            Perspective { Radians: > 0d and < double.Pi / 2d } => true,
            Parallel or Perspective => false,
        }, RhinoReason.OutOfRange, this);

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

    internal static Fin<CameraLens> Of(ViewportInfo camera, FrustumWindow window)
        => camera.IsParallelProjection
            ? camera.GetViewScale() is [var x, var y, var z]
                ? new Parallel(window.ShorterHalf) { Scale = new Vector3d(x, y, z) }
                : Fault.Of(RhinoReason.Missing, nameof(camera.GetViewScale))
            : new Perspective(double.Atan2(window.ShorterHalf, window.Near)) {
                TwoPoint = camera.IsTwoPointPerspectiveProjection || (camera.IsCameraUpLocked && !camera.IsFrustumTopBottomSymmetric),
            };

    internal Fin<Unit> Project(ViewportInfo camera, double distance, Vector3d up)
        => this switch {
            Parallel { Scale: var scale } =>
                Fault.Unless(camera.ChangeToParallelProjection(symmetricFrustum: true), RhinoReason.Declined, this)
                    .Bind(_ => Try.lift(() => camera.SetViewScale(scale.X, scale.Y, scale.Z)).Run()),
            Perspective { TwoPoint: true } => Fault.Unless(camera.ChangeToTwoPointPerspectiveProjection(distance, up, camera.Camera35mmLensLength), RhinoReason.Declined, this),
            Perspective => Fault.Unless(camera.ChangeToPerspectiveProjection(distance, symmetricFrustum: true, camera.Camera35mmLensLength), RhinoReason.Declined, this),
        };
}

public enum CameraMeasureAxis { Horizontal, Vertical, Diagonal }

public closed record CameraMeasure {
    public sealed record FieldOfView(CameraMeasureAxis Axis) : CameraMeasure;
    public sealed record Extent(CameraMeasureAxis Axis, LengthUnit Unit) : CameraMeasure;
    public sealed record FocalLength(Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Sensor = default) : CameraMeasure;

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
