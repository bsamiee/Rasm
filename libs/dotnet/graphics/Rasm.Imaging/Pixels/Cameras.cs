using System.Numerics;
using MathNet.Numerics;
using UnitsNet;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ViewWindow {
    public Vector2 Center { get; }
    public Vector2 Size { get; }

    public static Fin<ViewWindow> Centered(Angle field, PixelExtent extent) => Centered(2f * float.Tan((float)field.Radians.ToDouble() / 2f), extent);
    public static Fin<ViewWindow> Centered(float width, PixelExtent extent) => Validated(Vector2.Zero, new(width, width * extent.Height / extent.Width));

    public ViewWindow Raised(float height) => new(Center + new Vector2(0f, height), Size);

    public Matrix3x2 ToWindow(PixelExtent extent) =>
        Matrix3x2.CreateTranslation(-0.5f * extent.Point(Vector2.One)) * Matrix3x2.CreateScale(Size / extent.Point(new Vector2(1f, -1f))) * Matrix3x2.CreateTranslation(Center);

    public Matrix3x2 FromWindow(PixelExtent extent) =>
        Matrix3x2.CreateTranslation(-Center) * Matrix3x2.CreateScale(extent.Point(new Vector2(1f, -1f)) / Size) * Matrix3x2.CreateTranslation(0.5f * extent.Point(Vector2.One));

    public static Fin<ViewWindow> Validated(Vector2 center, Vector2 size) =>
        Fault.Unless(Vector2.AllWhereAllBitsSet(Vector2.IsFinite(center)) && size.X > 0f && size.Y > 0f && float.IsFinite(size.X) && float.IsFinite(size.Y), ImagingReason.Range, (center, size))
            .Map(_ => new ViewWindow(center, size));
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class LensFocus {
    public Length FocalLength { get; }
    public Length FocusDistance { get; }
    public double FNumber { get; }

    public static Fin<LensFocus> Validated(Length focalLength, Length focusDistance, double fNumber) =>
        Fault.Unless(focalLength > Length.Zero && focusDistance > focalLength && fNumber > 0d && double.IsFinite(fNumber), ImagingReason.Range, (focalLength, focusDistance, fNumber))
            .Map(_ => new LensFocus(focalLength, focusDistance, fNumber));
}

public sealed record LensDistortion {
    public LensDistortion(double k1, double k2, double p1, double p2, double k3) =>
        (K1, K2, P1, P2, K3, Fold) = (k1, k2, p1, p2, k3,
            FindRoots.Polynomial([1d, 3d * k1, 5d * k2, 7d * k3]).Where(static root => root.Imaginary is 0d && root.Real > 0d).Select(static root => root.Real).DefaultIfEmpty(double.PositiveInfinity).Min());

    public double K1 { get; }
    public double K2 { get; }
    public double P1 { get; }
    public double P2 { get; }
    public double K3 { get; }
    public double Fold { get; }
}

public sealed record Camera {
    public Camera(Matrix4x4 viewToWorld, Projection lens, Option<LensFocus> focus) =>
        (Location, Orientation, Lens, Focus) = (viewToWorld.Translation, Quaternion.Normalize(Quaternion.CreateFromRotationMatrix(viewToWorld)), lens, focus);

    public Vector3 Location { get; }
    public Quaternion Orientation { get; }
    public Projection Lens { get; }
    public Option<LensFocus> Focus { get; }

    public Matrix4x4 ViewToWorld => Matrix4x4.CreateFromQuaternion(Orientation) with { Translation = Location };
    public Matrix4x4 WorldToView => Matrix4x4.CreateTranslation(-Location) * Matrix4x4.CreateFromQuaternion(Quaternion.Conjugate(Orientation));
}
