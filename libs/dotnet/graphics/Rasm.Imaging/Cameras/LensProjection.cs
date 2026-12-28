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

public closed record LensProjection {
    public sealed record Rectilinear(PixelExtent Extent, ViewWindow Window, Option<LensDistortion> Distortion = default) : LensProjection(Extent);

    public sealed record Fitted(Rectilinear Distorted, float Alpha) : LensProjection(Distorted.Extent) {
        public Rectilinear Distorted { get; } = Distorted;
    }

    public sealed record Orthographic(PixelExtent Extent, ViewWindow Window) : LensProjection(Extent);

    public sealed record Equirectangular(PixelExtent Extent) : LensProjection(Extent);

    public sealed record Cylindrical(PixelExtent Extent, ViewWindow Window) : LensProjection(Extent);

    public sealed record Equidistant : LensProjection {
        public Angle Sweep { get; }

        private Equidistant(PixelExtent extent, Angle sweep) : base(extent) => Sweep = sweep;

        [MethodShape]
        public static Fin<Equidistant> Validated(PixelExtent extent, Angle sweep) => Opening(sweep, double.PositiveInfinity).Map(angle => new Equidistant(extent, angle));
    }

    public sealed record Equisolid : LensProjection {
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

    public sealed record Stereographic : LensProjection {
        public Angle Sweep { get; }

        private Stereographic(PixelExtent extent, Angle sweep) : base(extent) => Sweep = sweep;

        [MethodShape]
        public static Fin<Stereographic> Validated(PixelExtent extent, Angle sweep) => Opening(sweep, double.Tau).Map(angle => new Stereographic(extent, angle));
    }

    public sealed record Panini : LensProjection {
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

    private LensProjection(PixelExtent extent) => Extent = extent;

    public bool Upright => this is Equirectangular or Cylindrical or Panini;
    public (WrapMode Across, WrapMode Down) Wrap => this is Equirectangular ? (WrapMode.Periodic, WrapMode.Clamp) : (WrapMode.TransparentBlack, WrapMode.TransparentBlack);

    private static Fin<Angle> Opening(Angle angle, double limit) => (double)angle.Radians is > 0d and var radians && radians < limit ? angle : Fault.Of(ImagingReason.Range, angle);
}
