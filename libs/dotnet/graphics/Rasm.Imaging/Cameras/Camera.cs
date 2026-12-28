using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ViewWindow {
    public Vector2 Center { get; }
    public Vector2 Size { get; }

    public static Fin<ViewWindow> Centered(float width, PixelExtent extent) => Validated(Vector2.Zero, new(width, width * ((float)extent.Height / extent.Width)));

    public Fin<ViewWindow> Raised(float height) => Validated(Center + new Vector2(0f, height), Size);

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

    [MethodShape]
    public static Fin<LensFocus> Validated(UnitsNet.Length focalLength, UnitsNet.Length focusDistance, double fNumber)
        => Fault.Unless(
                focalLength > UnitsNet.Length.Zero && focusDistance > focalLength && QuantityValue.IsFinite(focusDistance.Value) && fNumber is > 0d and < double.PositiveInfinity,
                ImagingReason.Range, (focalLength, focusDistance, fNumber))
            .Map(_ => new LensFocus(focalLength, focusDistance, fNumber));

    public static Fin<LensFocus> Blurring(Projection view, UnitsNet.Length focusDistance, double blur)
        => Validated(UnitsNet.Length.FromMeters(double.Min(0.05d, (double)focusDistance.Meters / 8d)), focusDistance, 1d)
            .Bind(focus => Validated(focus.FocalLength, focusDistance, CameraTypes.lens_f_number(focus.Optics(view), (float)blur)));

    public Lens_focus Optics(Projection view) => new() {
        focal_length = (float)FocalLength.Meters, f_number = (float)FNumber, distance = (float)FocusDistance.Meters,
        sensor_height = (float)FocalLength.Meters * (view is Projection.Rectilinear flat ? flat.Window.Size.Y : 1f),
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
    public Fin<Matrix4x4> WorldToView
        => Matrix4x4.Invert(ViewToWorld, out Matrix4x4 inverse)
            && TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in inverse)))
                ? inverse
                : Fault.Of(ImagingReason.Range, ViewToWorld);
    public Option<Projection.Rectilinear> Rectilinear => Lens is Projection.Rectilinear rectilinear ? Some(rectilinear) : None;
}
