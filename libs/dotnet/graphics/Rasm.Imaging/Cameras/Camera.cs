using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ViewWindow {
    public Vector2 Center { get; }
    public Vector2 Size { get; }

    public static Fin<ViewWindow> Centered(float width, PixelExtent extent) => Validated(Vector2.Zero, new(width, width * ((float)extent.Height / extent.Width)));

    public Fin<ViewWindow> Raised(float height) => Validated(Center + new Vector2(0f, height), Size);

    internal ViewWindow Scaled(Vector2 scale) => new(Center * scale, Size * scale);

    [MethodShape]
    public static Fin<ViewWindow> Validated(Vector2 center, Vector2 size)
        => Fault.Unless(Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center) & Vector2.IsFinite(size) & Vector2.GreaterThan(size, Vector2.Zero)), ImagingReason.Range, (center, size))
            .Map(_ => new ViewWindow(center, size));
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class LensFocus {
    public UnitsNet.Length FocalLength { get; }
    public UnitsNet.Length FocusDistance { get; }
    public double FNumber { get; }

    [Description("Turn of the lens toward the top of the picture, which leans the plane that is sharp")]
    public Angle Tilt { get; }

    [Description("Turn of the lens toward the right of the picture")]
    public Angle Swing { get; }

    [Description("One over the meters by which the sharp surface comes closer toward a corner")]
    public double Curvature { get; }

    [MethodShape]
    public static Fin<LensFocus> Validated(
        UnitsNet.Length focalLength, UnitsNet.Length focusDistance, double fNumber, Angle tilt = default, Angle swing = default, double curvature = 0d)
        => Fault.Unless(
                focalLength > UnitsNet.Length.Zero && focusDistance > focalLength && QuantityValue.IsFinite(focusDistance.Value) && fNumber is > 0d and < double.PositiveInfinity
                && (double)tilt.Radians is >= -1.5d and <= 1.5d && (double)swing.Radians is >= -1.5d and <= 1.5d && double.IsFinite(curvature),
                ImagingReason.Range, (focalLength, focusDistance, fNumber, tilt, swing, curvature))
            .Map(_ => new LensFocus(focalLength, focusDistance, fNumber, tilt, swing, curvature));

    public static Fin<LensFocus> Blurring(Projection view, UnitsNet.Length focusDistance, double blur)
        => Validated(UnitsNet.Length.FromMeters(double.Min(0.05d, (double)focusDistance.Meters / 8d)), focusDistance, 1d)
            .Bind(focus => Validated(focus.FocalLength, focusDistance, CameraTypes.lens_f_number(focus.Optics(view), (float)blur)));

    [Description("The same focus with the lens turned until a plane is sharp, its normal toward the right, the top and the camera")]
    public LensFocus Facing(Vector3 normal) {
        Lens_focus optics = Optics(1f);
        return new(FocalLength, FocusDistance, FNumber,
            Angle.FromRadians(CameraTypes.lens_tilt(optics, normal.Y, normal.Z)), Angle.FromRadians(CameraTypes.lens_tilt(optics, normal.X, normal.Z)), Curvature);
    }

    [Description("Lens a share of the way through a pull, its distance even with the turn of the ring and its opening even in stops")]
    public LensFocus Pulled(LensFocus to, double share) {
        Lens_focus pulled = CameraTypes.lens_pulled(Optics(1f), to.Optics(1f), (float)share);
        return new(UnitsNet.Length.FromMeters(pulled.focal_length), UnitsNet.Length.FromMeters(pulled.distance), pulled.f_number,
            Angle.FromRadians(pulled.tilt.Y), Angle.FromRadians(pulled.tilt.X), pulled.curvature);
    }

    [Description("Width and height of the view at this focus over those at infinity. An anamorphic lens breathes less across")]
    public Vector2 Breathing(double squeeze = 1d) => CameraTypes.lens_breathing(Optics(1f), (float)squeeze);

    [Description("Picture value of a surface of 1 cd/m2, where the metered gray is 0.18")]
    public double Exposed(ShutterCurve shutter, double sensitivity, double transmission = 1d, double squeeze = 1d)
        => CameraTypes.lens_exposed(new Lens {
            focus = Optics(1f), pupil = new Lens_pupil { iris = new metal_iris_parameters { squeeze = (float)squeeze } },
            exposure = new imaging_exposure { shutter = shutter.Parameters, sensitivity = (float)sensitivity, transmission = (float)transmission },
        });

    public Lens_focus Optics(Projection view) => Optics((float)FocalLength.Meters * (view is Projection.Rectilinear flat ? flat.Window.Size.Y : 1f));

    private Lens_focus Optics(float sensorHeight) => new() {
        focal_length = (float)FocalLength.Meters, f_number = (float)FNumber, distance = (float)FocusDistance.Meters, sensor_height = sensorHeight,
        tilt = new Vector2((float)Swing.Radians, (float)Tilt.Radians), curvature = (float)Curvature,
    };
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class LensDistortion {
    public double K1 { get; }
    public double K2 { get; }
    public double P1 { get; }
    public double P2 { get; }
    public double K3 { get; }

    public double Fold
        => FindRoots.Polynomial([1d, 3d * K1, 5d * K2, 7d * K3])
            .Where(static root => root.Real > 0d && double.Abs(root.Imaginary) <= Precision.PositiveSinglePrecision * root.Real)
            .Select(static root => root.Real)
            .DefaultIfEmpty(double.PositiveInfinity)
            .Min();

    [MethodShape]
    public static Fin<LensDistortion> Validated(double k1, double k2, double p1, double p2, double k3)
        => TryCreate(k1, k2, p1, p2, k3, out LensDistortion? lens, out Fault<ImagingReason>? fault) ? lens : fault;

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref double k1, ref double k2, ref double p1, ref double p2, ref double k3)
        => validationError = TensorPrimitives.IsFiniteAll([(float)k1, (float)k2, (float)p1, (float)p2, (float)k3]) ? null : Fault.Of(ImagingReason.Range, (k1, k2, p1, p2, k3));
}

public sealed record Camera(Matrix4x4 ViewToWorld, Projection Lens, Option<LensFocus> Focus) {
    internal Quaternion Orientation => Quaternion.Normalize(Quaternion.CreateFromRotationMatrix(ViewToWorld));

    internal Quaternion Turned(Camera other) => Quaternion.Concatenate(other.Orientation, Quaternion.Conjugate(Orientation));

    [Description("Camera a share of the way through a pull of its focus, whose view breathes and zooms with the lens")]
    public Fin<Camera> Pulled(LensFocus to, double share, double squeeze = 1d)
        => from held in Focus.ToFin(Fault.Of(ImagingReason.Missing, this))
           let pulled = held.Pulled(to, share)
           let scale = pulled.Breathing(squeeze) / held.Breathing(squeeze) * (float)((double)held.FocalLength.Meters / (double)pulled.FocalLength.Meters)
           select this with { Lens = Rectilinear.Map(Projection (flat) => flat with { Window = flat.Window.Scaled(scale) }).IfNone(Lens), Focus = pulled };

    public Fin<Matrix4x4> WorldToView
        => Matrix4x4.Invert(ViewToWorld, out Matrix4x4 inverse)
            && TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in inverse)))
                ? inverse
                : Fault.Of(ImagingReason.Range, ViewToWorld);
    public Option<Projection.Rectilinear> Rectilinear => Lens is Projection.Rectilinear rectilinear ? Some(rectilinear) : None;
}
