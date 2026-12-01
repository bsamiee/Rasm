using System.Numerics;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DistanceField {

    // --- [FRAMES]

    public static float Band(ShortSideLength feather, PixelExtent extent, float scale = 1f) => float.Max((float)feather.Pixels(extent) * scale, 1f);

    public static Matrix3x2 Frame(PixelExtent extent, Vector2 center, Angle rotation) =>
        Matrix3x2.CreateTranslation(new Vector2(0.5f) - center) * Matrix3x2.CreateScale(1f / extent.ShortSide) * Matrix3x2.CreateRotation((float)rotation.Radians) * Matrix3x2.CreateScale(1f, -1f);

    // --- [PRIMITIVES]

    public sealed record Empty : DistanceField;

    public sealed record Ellipse(Vector2 Half, float Exponent) : DistanceField;

    public sealed record Box(Vector2 Half, float Roundness) : DistanceField;

    public sealed record Polygon(Vector2 Half, int Sides, float Inset, float Roundness) : DistanceField;

    public sealed record Ring(Vector2 Half, float Exponent, float Inset) : DistanceField;

    public sealed record Cross(Vector2 Half, float Inset, float Roundness) : DistanceField;

    public sealed record Heart(Vector2 Half) : DistanceField;

    public sealed record Triangle(Vector2 Half, float Apex, float Roundness) : DistanceField;

    public sealed record Capsule(Vector2 Start, Vector2 End, float From, float To) : DistanceField;

    // --- [COMPOSITION]

    public sealed record Placed(DistanceField Field, Vector2 Center, Angle Rotation) : DistanceField;

    public sealed record Inverted(DistanceField Field) : DistanceField;

    public sealed record Union(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Difference(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Intersection(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Morph(DistanceField First, DistanceField Second, float Progress) : DistanceField;
}

public sealed record BrickPattern(float RowHeight, float BrickWidth, float Offset, int OffsetFrequency, float Squash, int SquashFrequency, float MortarSize, float Band);

public sealed record Extinction(float Start, float AttenuationLength, Option<float> Cutoff = default);
