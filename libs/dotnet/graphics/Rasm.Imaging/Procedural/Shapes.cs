using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DistanceField {

    // --- [PRIMITIVES]

    public sealed record Empty : DistanceField;

    public sealed record Ellipse : DistanceField {
        public Vector2 Half { get; }
        public float Exponent { get; }

        private Ellipse(Vector2 half, float exponent) => (Half, Exponent) = (half, exponent);

        [MethodShape]
        public static Fin<Ellipse> Validated(Vector2 half, float exponent)
            => Fault.Unless(Positive(half.X) && Positive(half.Y) && Positive(exponent), ImagingReason.Degenerate, (half, exponent)).Map(_ => new Ellipse(half, exponent));
    }

    public sealed record Box(Vector2 Half, float Roundness) : DistanceField;

    public sealed record Polygon : DistanceField {
        public Vector2 Half { get; }
        public int Sides { get; }
        public float Inset { get; }
        public float Roundness { get; }

        private Polygon(Vector2 half, int sides, float inset, float roundness) => (Half, Sides, Inset, Roundness) = (half, sides, inset, roundness);

        [MethodShape]
        public static Fin<Polygon> Validated(Vector2 half, int sides, float inset, float roundness)
            => Fault.Unless(sides >= 3 && Positive(half.X) && float.IsFinite(inset) && float.IsFinite(roundness), ImagingReason.Degenerate, (half, sides, inset, roundness))
                .Map(_ => new Polygon(half, sides, inset, roundness));
    }

    public sealed record Ring(Ellipse Outline, float Inset) : DistanceField;

    public sealed record Cross(Vector2 Half, float Inset, float Roundness) : DistanceField;

    public sealed record Heart : DistanceField {
        public Vector2 Half { get; }

        private Heart(Vector2 half) => Half = half;

        [MethodShape]
        public static Fin<Heart> Validated(Vector2 half) => Fault.Unless(Positive(half.X), ImagingReason.Degenerate, half).Map(_ => new Heart(half));
    }

    public sealed record Triangle : DistanceField {
        public Vector2 Half { get; }
        public float Apex { get; }
        public float Roundness { get; }

        private Triangle(Vector2 half, float apex, float roundness) => (Half, Apex, Roundness) = (half, apex, roundness);

        [MethodShape]
        public static Fin<Triangle> Validated(Vector2 half, float apex, float roundness)
            => Fault.Unless(Positive(half.X) && Positive(half.Y) && float.IsFinite(apex) && float.IsFinite(roundness), ImagingReason.Degenerate, (half, apex, roundness))
                .Map(_ => new Triangle(half, apex, roundness));
    }

    public sealed record Capsule(Vector2 Start, Vector2 End, float From, float To) : DistanceField;

    private static bool Positive(float value) => value is > 0f and < float.PositiveInfinity;

    // --- [OPERATORS]

    public sealed record Placed(DistanceField Field, Vector2 Center, Angle Rotation) : DistanceField;

    public sealed record Inverted(DistanceField Field) : DistanceField;

    public sealed record Union(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Difference(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Intersection(DistanceField First, DistanceField Second, float Smoothing) : DistanceField;

    public sealed record Morph(DistanceField First, DistanceField Second, float Progress) : DistanceField;

    // --- [FRAMES]

    public static float Band(ShortSideLength feather, PixelExtent extent) => float.Max((float)feather.Pixels(extent), 1f);

    public static Matrix3x2 Frame(PixelExtent extent, Vector2 center, Angle rotation)
        => Matrix3x2.CreateTranslation(new Vector2(0.5f) - center) * Matrix3x2.CreateScale(new Vector2(1f, -1f) / extent.ShortSide) * Matrix3x2.CreateRotation(-(float)rotation.Radians);

    public static Vector2 Point(PixelExtent extent, UnitPoint at) => extent.Point(at.Vector - UnitPoint.Center.Vector) * new Vector2(1f, -1f) / extent.ShortSide;

    public static DistanceField HalfPlane(PixelExtent extent, Vector2 edge, Angle facing) {
        float reach = 2f * (extent.Width + extent.Height) / extent.ShortSide;
        (float sine, float cosine) = float.SinCos((float)facing.Radians);
        return new Placed(new Box(new Vector2(reach), 0f), edge - reach * new Vector2(cosine, sine), facing);
    }
}

public sealed record Extinction(float Start, float AttenuationLength, Option<float> Cutoff = default);
