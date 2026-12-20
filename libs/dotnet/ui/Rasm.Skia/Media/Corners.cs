using System.Numerics;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(Square))]
[ValidationError<Fault<SkiaReason>>]
public readonly partial struct Corners {
    internal Corners(Vector4 radii) : this(radii.X, radii.Y, radii.Z, radii.W) { }

    public float TopLeft { get; }
    public float TopRight { get; }
    public float BottomRight { get; }
    public float BottomLeft { get; }

    public Vector4 Clockwise => new(TopLeft, TopRight, BottomRight, BottomLeft);
    public Option<float> Uniform => Clockwise == new Vector4(TopLeft) ? Some(TopLeft) : None;
    public float Largest => float.Max(float.Max(TopLeft, TopRight), float.Max(BottomRight, BottomLeft));

    [MethodShape]
    public static Fin<Corners> Validated(float topLeft, float topRight, float bottomRight, float bottomLeft)
        => TryCreate(topLeft, topRight, bottomRight, bottomLeft, out Corners made, out Fault<SkiaReason>? fault) ? made : fault;

    public static Fin<Corners> Round(float radius) => Validated(radius, radius, radius, radius);

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float topLeft, ref float topRight, ref float bottomRight, ref float bottomLeft) {
        Vector4 radii = new(topLeft, topRight, bottomRight, bottomLeft);
        validationError = Vector4.AllWhereAllBitsSet(Vector4.IsFinite(radii)) && Vector4.GreaterThanOrEqualAll(radii, Vector4.Zero)
            ? null : Fault.Of(SkiaReason.Range, radii);
    }

    internal SKRoundRect Rounded(SKRect frame) {
        SKRoundRect shape = new();
        shape.SetRectRadii(frame, [new(TopLeft, TopLeft), new(TopRight, TopRight), new(BottomRight, BottomRight), new(BottomLeft, BottomLeft)]);
        return shape;
    }

    internal Corners Fitted(SKSize size) {
        double scale = size is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity }
            ? double.Min(1d, double.Min(size.Width / double.Max((double)TopLeft + TopRight, (double)BottomLeft + BottomRight),
                size.Height / double.Max((double)TopLeft + BottomLeft, (double)TopRight + BottomRight)))
            : 0d;
        return new((float)(TopLeft * scale), (float)(TopRight * scale), (float)(BottomRight * scale), (float)(BottomLeft * scale));
    }
}
