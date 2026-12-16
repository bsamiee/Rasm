using System.Numerics;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Processing;
using UnitsNet;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class FrameQuad {

    // --- [CORNERS]

    public Vector2 TopLeft { get; }
    public Vector2 TopRight { get; }
    public Vector2 BottomRight { get; }
    public Vector2 BottomLeft { get; }

    internal bool Mirrored => Turn(BottomLeft, TopLeft, TopRight) < 0f;

    [MethodShape]
    public static Fin<FrameQuad> Validated(Vector2 topLeft, Vector2 topRight, Vector2 bottomRight, Vector2 bottomLeft) {
        (Vector2 topLeft, Vector2 topRight, Vector2 bottomRight, Vector2 bottomLeft) corners = (topLeft, topRight, bottomRight, bottomLeft);
        return from _ in Fault.Unless(
                Seq(topLeft, topRight, bottomRight, bottomLeft).ForAll(static corner => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(corner)))
                && (Turn(bottomLeft, topLeft, topRight), Turn(topLeft, topRight, bottomRight), Turn(topRight, bottomRight, bottomLeft), Turn(bottomRight, bottomLeft, topLeft))
                is ( > 0f, > 0f, > 0f, > 0f) or ( < 0f, < 0f, < 0f, < 0f),
                ImagingReason.Degenerate, corners)
               from relative in Try.lift(() => new ProjectiveTransformBuilder()
                       .AppendQuadDistortion(Vector2.Zero, topRight - topLeft, bottomRight - topLeft, bottomLeft - topLeft)
                       .BuildMatrix(new Size(1, 1)))
                   .Run()
                   .MapFail(error => Fault.Of(ImagingReason.Degenerate, corners, inner: error))
               from inverse in float.IsNormal(relative.GetDeterminant()) && Matrix4x4.Invert(relative, out Matrix4x4 inverted) ? Fin.Succ(inverted) : Fault.Of(ImagingReason.Degenerate, corners)
               select new FrameQuad(
                   topLeft, topRight, bottomRight, bottomLeft,
                   relative * Matrix4x4.CreateTranslation(new Vector3(topLeft, 0f)), Matrix4x4.CreateTranslation(new Vector3(-topLeft, 0f)) * inverse);
    }

    private static float Turn(Vector2 previous, Vector2 corner, Vector2 next) => Vector2.Cross(corner - previous, next - corner);

    // --- [MAPPING]

    public Matrix4x4 Homography { get; }
    internal Matrix4x4 Inverse { get; }
}

public sealed record PanoramaView(Angle Heading, Angle Elevation, Angle Roll) {
    public Quaternion Rotation => Quaternion.CreateFromYawPitchRoll(-(float)Heading.Radians, (float)Elevation.Radians, (float)Roll.Radians);
}

public closed record Projection {
    private Projection(PixelExtent extent) => Extent = extent;

    public PixelExtent Extent { get; }
    public bool Upright => this is Equirectangular or Cylindrical or Panini;
    public (WrapMode Across, WrapMode Down) Wrap => this is Equirectangular ? (WrapMode.Periodic, WrapMode.Clamp) : (WrapMode.Black, WrapMode.Black);

    public sealed record Rectilinear(PixelExtent Extent, ViewWindow Window, Option<LensDistortion> Distortion = default) : Projection(Extent);

    public sealed record Fitted(Rectilinear Distorted, float Alpha) : Projection(Distorted.Extent) {
        public Rectilinear Distorted { get; } = Distorted;
    }

    public sealed record Orthographic(PixelExtent Extent, ViewWindow Window) : Projection(Extent);

    public sealed record Equirectangular(PixelExtent Extent) : Projection(Extent);

    public sealed record Cylindrical(PixelExtent Extent, ViewWindow Window) : Projection(Extent);

    public sealed record Equidistant : Projection {
        private Equidistant(PixelExtent extent, Angle sweep) : base(extent) => Sweep = sweep;

        public Angle Sweep { get; }

        [MethodShape]
        public static Fin<Equidistant> Validated(PixelExtent extent, Angle sweep)
            => Fault.Unless(Opening(sweep, double.PositiveInfinity), ImagingReason.Range, sweep).Map(_ => new Equidistant(extent, sweep));
    }

    public sealed record Equisolid(PixelExtent Extent, Angle Sweep, double FocalRatio) : Projection(Extent) {
        public static Equisolid MirrorBall(PixelExtent extent) => new(extent, Angle.FromRadians(double.Tau), (double)extent.ShortSide / extent.Width / 4d);
    }

    public sealed record Stereographic : Projection {
        private Stereographic(PixelExtent extent, Angle sweep) : base(extent) => Sweep = sweep;

        public Angle Sweep { get; }

        [MethodShape]
        public static Fin<Stereographic> Validated(PixelExtent extent, Angle sweep)
            => Fault.Unless(Opening(sweep, double.Tau), ImagingReason.Range, sweep).Map(_ => new Stereographic(extent, sweep));
    }

    public sealed record Panini : Projection {
        private Panini(PixelExtent extent, Angle field, float distance, float compression) : base(extent) => (Field, Distance, Compression) = (field, distance, compression);

        public Angle Field { get; }
        public float Distance { get; }
        public float Compression { get; }

        [MethodShape]
        public static Fin<Panini> Validated(PixelExtent extent, Angle field, float distance, float compression) {
            float half = (float)field.Radians / 2f;
            (float sine, float cosine) = float.SinCos(half);
            bool horizontal = distance + cosine > 0f && float.FusedMultiplyAdd(distance, cosine, 1f) > 0f;
            bool vertical = compression is 0f || (cosine > 0f && float.FusedMultiplyAdd(compression * sine, sine / (1f + cosine), cosine) > 0f);
            return Fault.Unless(half is > 0f and < float.Pi && float.IsNormal(half) && distance >= 0f && float.IsFinite(distance) && float.IsFinite(compression) && horizontal && vertical, ImagingReason.Range, (field, distance, compression))
                .Map(_ => new Panini(extent, field, distance, compression));
        }
    }

    private static bool Opening(Angle angle, double limit) => (double)angle.Radians is > 0d and var radians && radians < limit;
}
