using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Processing;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PanoramaView(Angle Heading, Angle Elevation, Angle Roll) {
    public Quaternion Rotation => Quaternion.CreateFromYawPitchRoll(-(float)Heading.Radians, (float)Elevation.Radians, (float)Roll.Radians);
}

public closed record Projection {
    public sealed record Rectilinear(PixelExtent Extent, ViewWindow Window, Option<LensDistortion> Distortion = default) : Projection(Extent) {
        [Description("Takes a pixel a turned camera sees to its place before the turn, which takes the camera's directions to those before it")]
        public Matrix4x4 Turned(Quaternion turn) {
            Vector2 step = Window.Size / new Vector2(Extent.Width, Extent.Height);
            Vector2 corner = Window.Center + new Vector2(-0.5f, 0.5f) * Window.Size;
            Matrix4x4 sight = new(step.X, 0f, 0f, 0f, 0f, -step.Y, 0f, 0f, 0f, 0f, 0f, 0f, corner.X, corner.Y, -1f, 0f);
            Matrix4x4 place = new(1f / step.X, 0f, 0f, 0f, 0f, -1f / step.Y, 0f, 0f, corner.X / step.X, -corner.Y / step.Y, 0f, -1f, 0f, 0f, 0f, 0f);
            return sight * Matrix4x4.CreateFromQuaternion(turn) * place;
        }
    }

    public sealed record Fitted(Rectilinear Distorted, float Alpha) : Projection(Distorted.Extent) {
        public Rectilinear Distorted { get; } = Distorted;
    }

    public sealed record Orthographic(PixelExtent Extent, ViewWindow Window) : Projection(Extent);

    public sealed record Equirectangular(PixelExtent Extent) : Projection(Extent);

    public sealed record Cylindrical(PixelExtent Extent, ViewWindow Window) : Projection(Extent);

    public sealed record Equidistant : Projection {
        public Angle Sweep { get; }

        private Equidistant(PixelExtent extent, Angle sweep) : base(extent) => Sweep = sweep;

        [MethodShape]
        public static Fin<Equidistant> Validated(PixelExtent extent, Angle sweep) => Opening(sweep, double.PositiveInfinity).Map(angle => new Equidistant(extent, angle));
    }

    public sealed record Equisolid : Projection {
        public Angle Sweep { get; }
        public double FocalRatio { get; }

        private Equisolid(PixelExtent extent, Angle sweep, double focalRatio) : base(extent) => (Sweep, FocalRatio) = (sweep, focalRatio);

        public static Equisolid MirrorBall(PixelExtent extent) => new(extent, Angle.FromRadians(double.Tau), (double)extent.ShortSide / extent.Width / 4d);

        [MethodShape]
        public static Fin<Equisolid> Validated(PixelExtent extent, Angle sweep, double focalRatio)
            => (double)sweep.Radians is > 0d and <= double.Tau && (float)focalRatio is > 0f and < float.PositiveInfinity and var ratio && float.IsFinite(0.5f / ratio)
                ? new Equisolid(extent, sweep, focalRatio)
                : Fault.Of(ImagingReason.Range, (sweep, focalRatio));
    }

    public sealed record Stereographic : Projection {
        public Angle Sweep { get; }

        private Stereographic(PixelExtent extent, Angle sweep) : base(extent) => Sweep = sweep;

        [MethodShape]
        public static Fin<Stereographic> Validated(PixelExtent extent, Angle sweep) => Opening(sweep, double.Tau).Map(angle => new Stereographic(extent, angle));
    }

    public sealed record Panini : Projection {
        public Angle Field { get; }
        public float Distance { get; }
        public float Compression { get; }

        private Panini(PixelExtent extent, Angle field, float distance, float compression) : base(extent) => (Field, Distance, Compression) = (field, distance, compression);

        [MethodShape]
        public static Fin<Panini> Validated(PixelExtent extent, Angle field, float distance, float compression) {
            float half = (float)field.Radians / 2f;
            (float sine, float cosine) = float.SinCos(half);
            bool horizontal = distance + cosine > 0f && float.FusedMultiplyAdd(distance, cosine, 1f) > 0f;
            bool vertical = compression is 0f || (cosine > 0f && float.FusedMultiplyAdd(compression * sine, sine / (1f + cosine), cosine) > 0f);
            return Fault.Unless(
                    half is > 0f and < float.Pi && float.IsNormal(half) && distance is >= 0f and < float.PositiveInfinity && float.IsFinite(compression) && horizontal && vertical,
                    ImagingReason.Range, (field, distance, compression))
                .Map(_ => new Panini(extent, field, distance, compression));
        }
    }

    public PixelExtent Extent { get; }

    private Projection(PixelExtent extent) => Extent = extent;

    public bool Upright => this is Equirectangular or Cylindrical or Panini;
    public (WrapMode Across, WrapMode Down) Wrap => this is Equirectangular ? (WrapMode.Periodic, WrapMode.Clamp) : (WrapMode.Black, WrapMode.Black);

    private static Fin<Angle> Opening(Angle angle, double limit) => (double)angle.Radians is > 0d and var radians && radians < limit ? angle : Fault.Of(ImagingReason.Range, angle);
}
