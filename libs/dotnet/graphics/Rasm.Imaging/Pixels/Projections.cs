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

    public static Fin<FrameQuad> Validated(Vector2 topLeft, Vector2 topRight, Vector2 bottomRight, Vector2 bottomLeft) =>
        Fault.Unless(Seq(topLeft, topRight, bottomRight, bottomLeft).ForAll(static corner => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(corner)))
            && (Turn(bottomLeft, topLeft, topRight), Turn(topLeft, topRight, bottomRight), Turn(topRight, bottomRight, bottomLeft), Turn(bottomRight, bottomLeft, topLeft))
            is ( > 0f, > 0f, > 0f, > 0f) or ( < 0f, < 0f, < 0f, < 0f), ImagingReason.Degenerate, (topLeft, topRight, bottomRight, bottomLeft))
            .Map(_ => Solved([(Vector2.Zero, topLeft), (Vector2.UnitX, topRight), (Vector2.One, bottomRight), (Vector2.UnitY, bottomLeft)]) switch {
                var map => new FrameQuad(topLeft, topRight, bottomRight, bottomLeft, Planar(map), Planar(map.Inverse())),
            });

    private static float Turn(Vector2 previous, Vector2 corner, Vector2 next) => Vector2.Cross(corner - previous, next - corner);

    // --- [MAPPING]

    public Matrix4x4 Homography { get; }
    public Matrix4x4 Inverse { get; }

    private static Matrix<double> Solved(Seq<(Vector2 Unit, Vector2 Corner)> pairs) {
        Matrix<double> system = Matrix<double>.Build.DenseOfRowArrays(pairs.Bind(static pair => Seq<double[]>(
            [pair.Unit.X, pair.Unit.Y, 1d, 0d, 0d, 0d, -pair.Unit.X * pair.Corner.X, -pair.Unit.Y * pair.Corner.X],
            [0d, 0d, 0d, pair.Unit.X, pair.Unit.Y, 1d, -pair.Unit.X * pair.Corner.Y, -pair.Unit.Y * pair.Corner.Y])));
        Matrix<double> corners = Matrix<double>.Build.Dense(8, 1, [.. pairs.Bind(static pair => Seq<double>(pair.Corner.X, pair.Corner.Y))]);
        return Matrix<double>.Build.DenseOfRowMajor(3, 3, [.. system.Solve(corners).Column(0), 1d]);
    }

    private static Matrix4x4 Planar(Matrix<double> map) =>
        new(
            (float)map[0, 0], (float)map[1, 0], 0f, (float)map[2, 0],
            (float)map[0, 1], (float)map[1, 1], 0f, (float)map[2, 1],
            0f, 0f, 1f, 0f,
            (float)map[0, 2], (float)map[1, 2], 0f, (float)map[2, 2]);
}

public sealed record PanoramaView(Angle Heading, Angle Elevation, Angle Roll) {
    public Quaternion Rotation => Quaternion.CreateFromYawPitchRoll(-(float)Heading.Radians, (float)Elevation.Radians, (float)Roll.Radians);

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

        public static Fin<Equidistant> Validated(PixelExtent extent, Angle sweep) =>
            Fault.Unless(Opening(sweep, double.PositiveInfinity), ImagingReason.Range, sweep).Map(_ => new Equidistant(extent, sweep));
    }

    public sealed record Equisolid(PixelExtent Extent, Angle Sweep, double FocalRatio) : Projection(Extent) {
        public static Equisolid MirrorBall(PixelExtent extent) => new(extent, Angle.FromRadians(double.Tau), (double)extent.ShortSide / extent.Width / 4d);
    }

    public sealed record Stereographic : Projection {
        private Stereographic(PixelExtent extent, Angle sweep) : base(extent) => Sweep = sweep;

        public Angle Sweep { get; }

        public static Fin<Stereographic> Validated(PixelExtent extent, Angle sweep) =>
            Fault.Unless(Opening(sweep, double.Tau), ImagingReason.Range, sweep).Map(_ => new Stereographic(extent, sweep));
    }

    public sealed record Panini : Projection {
        private Panini(PixelExtent extent, Angle field, float distance, float compression) : base(extent) => (Field, Distance, Compression) = (field, distance, compression);

        public Angle Field { get; }
        public float Distance { get; }
        public float Compression { get; }

        public static Fin<Panini> Validated(PixelExtent extent, Angle field, float distance, float compression) =>
            Fault.Unless(Opening(field, double.Tau) && distance >= 0f && float.IsFinite(distance) && float.IsFinite(compression), ImagingReason.Range, (field, distance, compression))
                .Map(_ => new Panini(extent, field, distance, compression));
    }

    private static bool Opening(Angle angle, double limit) => (double)angle.Radians is > 0d and var radians && radians < limit;
}
