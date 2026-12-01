using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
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

    public bool Mirrored => Turn(BottomLeft, TopLeft, TopRight) < 0f;

    public FrameQuad FlippedHorizontal => new(TopRight, TopLeft, BottomLeft, BottomRight);
    public FrameQuad FlippedVertical => new(BottomLeft, BottomRight, TopRight, TopLeft);
    public FrameQuad Turned => new(BottomLeft, TopLeft, TopRight, BottomRight);

    public static Fin<FrameQuad> Validated(Vector2 topLeft, Vector2 topRight, Vector2 bottomRight, Vector2 bottomLeft) =>
        Fault.Unless((Turn(bottomLeft, topLeft, topRight), Turn(topLeft, topRight, bottomRight), Turn(topRight, bottomRight, bottomLeft), Turn(bottomRight, bottomLeft, topLeft))
            is ( > 0f, > 0f, > 0f, > 0f) or ( < 0f, < 0f, < 0f, < 0f), ImagingReason.Degenerate, (topLeft, topRight, bottomRight, bottomLeft)).Map(_ => new FrameQuad(topLeft, topRight, bottomRight, bottomLeft));

    private static float Turn(Vector2 previous, Vector2 corner, Vector2 next) => Vector2.Cross(corner - previous, next - corner);

    // --- [MAPPING]

    public Matrix<double> Homography {
        get {
            Seq<(Vector2 Unit, Vector2 Corner)> pairs = [(Vector2.Zero, TopLeft), (Vector2.UnitX, TopRight), (Vector2.One, BottomRight), (Vector2.UnitY, BottomLeft)];
            Matrix<double> system = Matrix<double>.Build.DenseOfRowArrays(pairs.Bind(static pair => Seq<double[]>(
                [pair.Unit.X, pair.Unit.Y, 1d, 0d, 0d, 0d, -pair.Unit.X * pair.Corner.X, -pair.Unit.Y * pair.Corner.X],
                [0d, 0d, 0d, pair.Unit.X, pair.Unit.Y, 1d, -pair.Unit.X * pair.Corner.Y, -pair.Unit.Y * pair.Corner.Y])));
            Matrix<double> corners = Matrix<double>.Build.Dense(8, 1, [.. pairs.Bind(static pair => Seq<double>(pair.Corner.X, pair.Corner.Y))]);
            return Matrix<double>.Build.DenseOfRowMajor(3, 3, [.. system.Solve(corners).Column(0), 1d]);
        }
    }

    public Func<Vector2, Option<Vector2>> Mapping() {
        Matrix<double> map = Homography;
        Matrix4x4 rows = new(
            (float)map[0, 0], (float)map[1, 0], (float)map[2, 0], 0f,
            (float)map[0, 1], (float)map[1, 1], (float)map[2, 1], 0f,
            (float)map[0, 2], (float)map[1, 2], (float)map[2, 2], 0f,
            0f, 0f, 0f, 1f);
        return point =>
            from input in Vector2.AllWhereAllBitsSet(Vector2.IsFinite(point)) ? Some(point) : None
            let mapped = Vector3.Transform(new Vector3(input, 1f), rows)
            from w in mapped.Z > 0f ? Some(mapped.Z) : None
            let located = new Vector2(mapped.X, mapped.Y) / w
            where Vector2.AllWhereAllBitsSet(Vector2.IsFinite(located))
            select located;
    }
}

public sealed record PanoramaView(Angle Heading, Angle Elevation, Angle Roll) {
    public Quaternion Rotation => Quaternion.CreateFromYawPitchRoll(-(float)Heading.Radians.ToDouble(), (float)Elevation.Radians.ToDouble(), (float)Roll.Radians.ToDouble());

    public static Option<PanoramaView> Facing(Vector3 left, Vector3 right) =>
        from normal in Vector3.AllWhereAllBitsSet(Vector3.IsFinite(left) & Vector3.IsFinite(right)) && Vector3.Cross(left, right) is var cross && cross != Vector3.Zero ? Some(cross) : None
        let forward = Vector3.Normalize(left) + Vector3.Normalize(right)
        let across = Vector3.Cross(normal, forward)
        let heading = double.Atan2(forward.X, -forward.Z)
        let elevation = double.Atan2(forward.Y, double.Hypot(forward.X, forward.Z))
        let yaw = double.SinCos(heading)
        let pitch = double.SinCos(elevation)
        select new PanoramaView(Angle.FromRadians(heading), Angle.FromRadians(elevation),
            Angle.FromRadians(double.Atan2((-across.X * yaw.Sin * pitch.Sin) + (across.Y * pitch.Cos) + (across.Z * yaw.Cos * pitch.Sin), (across.X * yaw.Cos) + (across.Z * yaw.Sin))));
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Projection {
    private Projection(PixelExtent extent, bool upright, (WrapMode Across, WrapMode Down) wrap) => (Extent, Upright, Wrap) = (extent, upright, wrap);

    private Projection(PixelExtent extent, bool upright = false) : this(extent, upright, (WrapMode.Black, WrapMode.Black)) { }

    public PixelExtent Extent { get; }
    public bool Upright { get; }
    public (WrapMode Across, WrapMode Down) Wrap { get; }

    public sealed record Rectilinear(PixelExtent Extent, ViewWindow Window, Option<LensDistortion> Distortion = default) : Projection(Extent);

    public sealed record Fitted(Rectilinear Distorted, float Alpha) : Projection(Distorted.Extent);

    public sealed record Orthographic(PixelExtent Extent, ViewWindow Window) : Projection(Extent);

    public sealed record Equirectangular(PixelExtent Extent) : Projection(Extent, upright: true, (WrapMode.Periodic, WrapMode.Clamp));

    public sealed record Cylindrical(PixelExtent Extent, ViewWindow Window) : Projection(Extent, upright: true);

    public sealed record Equidistant(PixelExtent Extent, Angle Sweep) : Projection(Extent);

    public sealed record Equisolid(PixelExtent Extent, Angle Sweep, double FocalRatio) : Projection(Extent) {
        public static Equisolid MirrorBall(PixelExtent extent) => new(extent, Angle.FromRadians(double.Tau), (double)extent.ShortSide / extent.Width / 4d);
    }

    public sealed record Stereographic(PixelExtent Extent, Angle Sweep) : Projection(Extent);

    public sealed record Panini(PixelExtent Extent, Angle Field, float Distance, float Compression) : Projection(Extent, upright: true);
}
