using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DistanceField {

    // --- [FRAMES]

    public static float Band(ShortSideLength feather, PixelExtent extent) => float.Max((float)feather.Pixels(extent), 1f);

    public static Matrix3x2 Frame(PixelExtent extent, Vector2 center, Angle rotation) =>
        Matrix3x2.CreateTranslation(new Vector2(0.5f) - center) * Matrix3x2.CreateScale(new Vector2(1f, -1f) / extent.ShortSide) * Matrix3x2.CreateRotation(-(float)rotation.Radians);

    // --- [PRIMITIVES]

    public sealed record Empty : DistanceField;

    public sealed record Ellipse : DistanceField {
        private Ellipse(Vector2 half, float exponent) => (Half, Exponent) = (half, exponent);

        public Vector2 Half { get; }
        public float Exponent { get; }

        public static Fin<Ellipse> Validated(Vector2 half, float exponent) =>
            Fault.Unless(Positive(half.X) && Positive(half.Y) && Positive(exponent), ImagingReason.Degenerate, (half, exponent)).Map(_ => new Ellipse(half, exponent));
    }

    public sealed record Box(Vector2 Half, float Roundness) : DistanceField;

    public sealed record Polygon : DistanceField {
        private Polygon(Vector2 half, int sides, float inset, float roundness) => (Half, Sides, Inset, Roundness) = (half, sides, inset, roundness);

        public Vector2 Half { get; }
        public int Sides { get; }
        public float Inset { get; }
        public float Roundness { get; }

        public static Fin<Polygon> Validated(Vector2 half, int sides, float inset, float roundness) =>
            Fault.Unless(sides >= 3, ImagingReason.Degenerate, sides).Map(_ => new Polygon(half, sides, inset, roundness));
    }

    public sealed record Ring : DistanceField {
        private Ring(Vector2 half, float exponent, float inset) => (Half, Exponent, Inset) = (half, exponent, inset);

        public Vector2 Half { get; }
        public float Exponent { get; }
        public float Inset { get; }

        public static Fin<Ring> Validated(Vector2 half, float exponent, float inset) =>
            Fault.Unless(Positive(half.X) && Positive(half.Y) && Positive(exponent), ImagingReason.Degenerate, (half, exponent)).Map(_ => new Ring(half, exponent, inset));
    }

    public sealed record Cross(Vector2 Half, float Inset, float Roundness) : DistanceField;

    public sealed record Heart : DistanceField {
        private Heart(Vector2 half) => Half = half;

        public Vector2 Half { get; }

        public static Fin<Heart> Validated(Vector2 half) => Fault.Unless(Positive(half.X), ImagingReason.Degenerate, half).Map(_ => new Heart(half));
    }

    public sealed record Triangle : DistanceField {
        private Triangle(Vector2 half, float apex, float roundness) => (Half, Apex, Roundness) = (half, apex, roundness);

        public Vector2 Half { get; }
        public float Apex { get; }
        public float Roundness { get; }

        public static Fin<Triangle> Validated(Vector2 half, float apex, float roundness) =>
            Fault.Unless(Positive(half.X) && Positive(half.Y), ImagingReason.Degenerate, half).Map(_ => new Triangle(half, apex, roundness));
    }

    public sealed record Capsule(Vector2 Start, Vector2 End, float From, float To) : DistanceField;

    private static bool Positive(float value) => value > 0f && float.IsFinite(value);

    // --- [OPERATORS]

    public sealed record Placed(DistanceField Field, Vector2 Center, Angle Rotation) : DistanceField;

    public sealed record Inverted(DistanceField Field) : DistanceField;

    public sealed record Union(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Difference(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Intersection(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Morph(DistanceField First, DistanceField Second, float Progress) : DistanceField;
}

public sealed record Extinction(float Start, float AttenuationLength, Option<float> Cutoff = default);

public abstract partial record ProceduralField {
    public sealed record ShapeLayer(
        PixelPass Distances, Matrix3x2 Frame, Unicolour Outline, Option<Unicolour> Fill, ColorEncoding Encoding, float Band, float OutlineOffset, float OutlineWidth, float Roughness, bool Inverted,
        HashSeed Seed) : ProceduralField;

    public sealed record Bolt(
        Matrix3x2 Frame, float Length, float Thickness, float Displacement, float Reach, Angle BranchAngle, float Taper, float Clock, int Depth, int Branches, HashSeed Seed) : ProceduralField;
}
