using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Panorama : IEffect<Panorama> {
    public PanoramaProjection Output { get; init; } = new PanoramaProjection.Rectilinear();
    [Usual(-double.Pi, double.Pi)] public Angle Heading { get; init; } = Angle.Zero;
    public Angle Elevation { get; init; } = Angle.Zero;
    public Angle Roll { get; init; } = Angle.Zero;
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static Panorama Default { get; } = new() { Heading = Angle.FromDegrees(5) };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where Output is not PanoramaProjection.Rectilinear || (Heading, Elevation, Roll) != (Angle.Zero, Angle.Zero, Angle.Zero)
            select (Camera: camera, Rendering: rendering))
            .Traverse(view => Output.Of(view.Rendering).Map(EffectResult (projection) => new EffectResult.Movement(CoordinateMap.Reprojection.Panorama(
                view.Camera, projection, new PanoramaView(Heading, Elevation, Roll), Sampler))))
            .As();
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
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);

        public static Equisolid MirrorBall { get; } = new(FullTurn: 1f) { Sweep = Angle.FromDegrees(360) };
    }

    public sealed record Stereographic : PanoramaProjection {
        [Range(0d, double.Tau)] public Angle Sweep { get; init; } = Angle.FromDegrees(180);
    }

    public sealed record Panini([property: Range(0f, float.MaxValue)] float Distance = 1f, float Compression = 0f) : PanoramaProjection {
        [Range(0d, double.Tau)] public Angle Field { get; init; } = Angle.FromDegrees(60);
    }

    public Fin<Projection> Of(Projection.Rectilinear rendering)
        => this switch {
            Rectilinear => rendering,
            Equirectangular => new Projection.Equirectangular(rendering.Extent),
            Cylindrical cylindrical => ViewWindow.Centered((float)cylindrical.Sweep.Radians, rendering.Extent)
                .Bind(window => window.Raised(cylindrical.Height))
                .Map(Projection (window) => new Projection.Cylindrical(rendering.Extent, window)),
            Equidistant equidistant => Projection.Equidistant.Validated(rendering.Extent, equidistant.Sweep).Map(static Projection (projection) => projection),
            Equisolid equisolid => Projection.Equisolid.Validated(
                    rendering.Extent, equisolid.Sweep, equisolid.FullTurn * Projection.Equisolid.MirrorBall(rendering.Extent).FocalRatio)
                .Map(static Projection (projection) => projection),
            Stereographic stereographic => Projection.Stereographic.Validated(rendering.Extent, stereographic.Sweep).Map(static Projection (projection) => projection),
            Panini panini => Projection.Panini.Validated(rendering.Extent, panini.Field, panini.Distance, panini.Compression).Map(static Projection (projection) => projection),
        };
}
