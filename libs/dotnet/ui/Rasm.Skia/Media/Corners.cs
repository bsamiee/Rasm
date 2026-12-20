using System.Numerics;
using SkiaSharp;

namespace Rasm.Skia.Media;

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

    internal float[] Radii => [TopLeft, TopRight, BottomRight, BottomLeft];

    [MethodShape]
    public static Fin<Corners> Validated(float topLeft, float topRight, float bottomRight, float bottomLeft)
        => TryCreate(topLeft, topRight, bottomRight, bottomLeft, out Corners made, out Fault<SkiaReason>? fault) ? made : fault;

    public static Fin<Corners> Round(float radius) => Validated(radius, radius, radius, radius);

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float topLeft, ref float topRight, ref float bottomRight, ref float bottomLeft) {
        Vector4 radii = new(topLeft, topRight, bottomRight, bottomLeft);
        validationError = Vector4.AllWhereAllBitsSet(Vector4.IsFinite(radii)) && Vector4.GreaterThanOrEqualAll(radii, Vector4.Zero)
            ? null : Fault.Of(SkiaReason.Range, radii);
    }

    internal Corners Within(SKRect outer, SKRect inner)
        => new(Vector4.Max(Vector4.Zero, Clockwise - Vector4.Max(
            new Vector4(inner.Left - outer.Left, outer.Right - inner.Right, outer.Right - inner.Right, inner.Left - outer.Left),
            Vector4.Max(Vector4.Zero, new Vector4(inner.Top - outer.Top, inner.Top - outer.Top, outer.Bottom - inner.Bottom, outer.Bottom - inner.Bottom)))));

    internal SKRoundRect Rounded(SKRect frame) {
        ReadOnlySpan<SKPoint> radii = [new(TopLeft, TopLeft), new(TopRight, TopRight), new(BottomRight, BottomRight), new(BottomLeft, BottomLeft)];
        SKRoundRect shape = new();
        shape.SetRectRadii(frame, radii);
        return shape;
    }

    internal Corners Fitted(SKSize size) {
        Vector4 sides = Clockwise + Vector4.Shuffle(Clockwise, 1, 2, 3, 0);
        Vector4 ratios = Vector4.ConditionalSelect(Vector4.GreaterThan(sides, Vector4.Zero), new Vector4(size.Width, size.Height, size.Width, size.Height) / sides, Vector4.One);
        return new(Clockwise * float.Clamp(float.Min(float.Min(ratios.X, ratios.Y), float.Min(ratios.Z, ratios.W)), 0f, 1f));
    }
}
