using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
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

    public PixelExtent Extent { get; private init; }
    private ViewWindow? Framing { get; init; }

    private LensProjection(PixelExtent extent) => Extent = extent;

    public bool Upright => this is Equirectangular or Cylindrical or Panini;
    public (WrapMode Across, WrapMode Down) Wrap => this is Equirectangular ? (WrapMode.Periodic, WrapMode.Clamp) : (WrapMode.TransparentBlack, WrapMode.TransparentBlack);

    internal LensProjection Framed(PixelExtent extent, ViewWindow window)
        => this switch {
            Rectilinear flat => new Rectilinear(extent, window, flat.Distortion),
            Fitted => new Rectilinear(extent, window),
            Orthographic => new Orthographic(extent, window),
            Cylindrical => new Cylindrical(extent, window),
            Equirectangular or Equidistant or Equisolid or Stereographic or Panini => this with { Extent = extent, Framing = window },
        };

    public shading_camera_lens Parameters() {
        shading_camera_lens lens = new() { width = (uint)Extent.Width, height = (uint)Extent.Height };
        shading_camera_lens shown = this switch {
            Rectilinear flat => lens with {
                kind = shading_camera_projection.rectilinear,
                center = flat.Window.Center,
                size = flat.Window.Size,
                distortion = flat.Distortion.Map(static bent => bent.Parameters()).IfNone(default(shading_camera_distortion)),
            },
            Fitted fitted => ShadingTypes.shading_camera_straightened(fitted.Distorted.Parameters(), fitted.Alpha),
            Orthographic flat => lens with { kind = shading_camera_projection.orthographic, center = flat.Window.Center, size = flat.Window.Size },
            Cylindrical cylinder => lens with { kind = shading_camera_projection.cylindrical, center = cylinder.Window.Center, size = cylinder.Window.Size },
            Equirectangular => lens with { kind = shading_camera_projection.equirectangular, size = new Vector2(float.Tau, float.Pi) },
            Equidistant round => ShadingTypes.shading_camera_spanning(
                lens with { kind = shading_camera_projection.fisheye, sweep = (float)round.Sweep.Radians }, (float)round.Sweep.Radians, Extent.ShortSide),
            Equisolid solid => lens with {
                kind = shading_camera_projection.fisheye,
                factor = -0.5f,
                sweep = (float)solid.Sweep.Radians,
                size = new Vector2(1f, (float)Extent.Height / Extent.Width) / (float)solid.FocalRatio,
            },
            Stereographic stereo => ShadingTypes.shading_camera_spanning(
                lens with { kind = shading_camera_projection.fisheye, factor = 0.5f }, (float)stereo.Sweep.Radians, Extent.Width),
            Panini wide => ShadingTypes.shading_camera_spanning(
                lens with { kind = shading_camera_projection.panini, panini = new Vector2(wide.Distance, wide.Compression) }, (float)wide.Field.Radians, Extent.Width),
        };
        return Framing is null ? shown : shown with { center = Framing.Center, size = Framing.Size };
    }

    private static Fin<Angle> Opening(Angle angle, double limit) => (double)angle.Radians is > 0d and var radians && radians < limit ? angle : Fault.Of(ImagingReason.Range, angle);
}
