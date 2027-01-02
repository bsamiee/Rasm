using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Panorama : WarpEffect, IEffect<Panorama> {
    public static Panorama Default { get; } = new() { Heading = Angle.FromDegrees(5) };

    public PanoramaProjection Output { get; init; } = new PanoramaProjection.Rectilinear();

    [Usual(-double.Pi, double.Pi)] public Angle Heading { get; init; } = Angle.Zero;

    public Angle Elevation { get; init; } = Angle.Zero;
    public Angle Roll { get; init; } = Angle.Zero;
    public Sampler Sampler { get; init; } = Sampler.Default;

    private protected override Fin<Warp> Moving(EffectContext context)
        => context.WholeView.ToOption()
            .Filter(camera => camera.Lens is not LensProjection.Rectilinear || Output is not PanoramaProjection.Rectilinear || (Heading, Elevation, Roll) != (Angle.Zero, Angle.Zero, Angle.Zero))
            .Traverse(camera => Output.Of(camera.Lens, camera.Focus).Map(shown => {
                Vector3 up = Vector3.Transform(Vector3.UnitZ, Quaternion.Conjugate(camera.Orientation));
                Quaternion turn = new PanoramaView(Heading, Elevation, Roll).Rotation;
                Quaternion level = Quaternion.CreateFromYawPitchRoll(0f, float.Atan2(-up.Z, float.Hypot(up.X, up.Y)), float.Atan2(up.X, up.Y));
                return new Warp(new WarpMap.Lens(shown, camera.Lens, Quaternion.Conjugate(shown.Upright ? turn * level : turn))) { Sampler = Sampler };
            })).As().Map(static warp => warp.IfNone(Warp.Unmoved));
}

public closed record PanoramaProjection {
    public sealed record Rectilinear : PanoramaProjection;
    public sealed record Equirectangular : PanoramaProjection;

    public sealed record Cylindrical(float Height = 0f) : PanoramaProjection {
        [Range(0d, double.PositiveInfinity)] public Angle Sweep { get; init; } = Angle.FromDegrees(180);
    }

    public sealed record Equidistant : PanoramaProjection {
        [Range(0d, double.PositiveInfinity)] public Angle Sweep { get; init; } = Angle.FromDegrees(180);
    }

    public sealed record Equisolid(float FullTurn = 2f * 10.5f / 12f) : PanoramaProjection {
        public static Equisolid MirrorBall { get; } = new(FullTurn: 1f) { Sweep = Angle.FromDegrees(360) };

        public Angle Sweep { get; init; } = Angle.FromDegrees(180);
    }

    public sealed record Stereographic : PanoramaProjection {
        [Range(0d, double.Tau)] public Angle Sweep { get; init; } = Angle.FromDegrees(180);
    }

    public sealed record Panini([property: Range(0f, float.MaxValue)] float Distance = 1f, float Compression = 0f) : PanoramaProjection {
        [Range(0d, double.Tau)] public Angle Field { get; init; } = Angle.FromDegrees(60);
    }

    public Fin<LensProjection> Of(LensProjection rendering, Option<LensFocus> focus = default) {
        PixelExtent extent = rendering.Extent;
        return this switch {
            Rectilinear when rendering is LensProjection.Rectilinear => rendering,
            Rectilinear => focus.IfNone(LensFocus.Default).Projected(extent),
            Equirectangular => new LensProjection.Equirectangular(extent),
            Cylindrical cylindrical => ViewWindow.Centered((float)cylindrical.Sweep.Radians, extent).Bind(window => window.Raised(cylindrical.Height))
                .Map(LensProjection (window) => new LensProjection.Cylindrical(extent, window)),
            Equidistant equidistant => LensProjection.Equidistant.Validated(extent, equidistant.Sweep).Map(static LensProjection (projection) => projection),
            Equisolid equisolid => LensProjection.Equisolid.Validated(extent, equisolid.Sweep, equisolid.FullTurn * LensProjection.Equisolid.MirrorBall(extent).FocalRatio)
                .Map(static LensProjection (projection) => projection),
            Stereographic stereographic => LensProjection.Stereographic.Validated(extent, stereographic.Sweep).Map(static LensProjection (projection) => projection),
            Panini panini => LensProjection.Panini.Validated(extent, panini.Field, panini.Distance, panini.Compression).Map(static LensProjection (projection) => projection),
        };
    }
}
