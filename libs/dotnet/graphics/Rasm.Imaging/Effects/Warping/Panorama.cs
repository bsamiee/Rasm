using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Panorama : IEffect<Panorama> {
    public PanoramaProjection Output { get; init; } = new PanoramaProjection.Rectilinear();
    public Angle Heading { get; init; } = Angle.Zero;
    public Angle Elevation { get; init; } = Angle.Zero;
    public Angle Roll { get; init; } = Angle.Zero;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static Panorama Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where this with { Resampling = Default.Resampling } != Default
            select (Camera: camera, Rendering: rendering))
            .Traverse(view => Output.Of(view.Rendering).Map(projection => input.Through(CoordinateMap.Reprojection.Panorama(
                view.Camera, projection, new PanoramaView(Heading, Elevation, Roll), Resampling.Sampling, Resampling.Edges))))
            .As();
}

public closed record PanoramaProjection {
    public sealed record Rectilinear : PanoramaProjection;

    public sealed record Equirectangular : PanoramaProjection;

    public sealed record Cylindrical(float Height = 0f) : PanoramaProjection, IDomains<Cylindrical> {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);

        public static Seq<DomainRule<Cylindrical>> Domains { get; } = [DomainRule.Of((Cylindrical held) => held.Sweep, static _ => Scale.Angle.Above(0d))];
    }

    public sealed record Equidistant : PanoramaProjection, IDomains<Equidistant> {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);

        public static Seq<DomainRule<Equidistant>> Domains { get; } = [DomainRule.Of((Equidistant held) => held.Sweep, static _ => Scale.Angle.Above(0d))];
    }

    public sealed record Equisolid(float FullTurn = 2f * 10.5f / 12f) : PanoramaProjection {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);
    }

    public sealed record MirrorBall : PanoramaProjection;

    public sealed record Stereographic : PanoramaProjection, IDomains<Stereographic> {
        public Angle Sweep { get; init; } = Angle.FromDegrees(180);

        public static Seq<DomainRule<Stereographic>> Domains { get; } = [DomainRule.Of((Stereographic held) => held.Sweep, static _ => Scale.Angle.Within(0d, double.Tau))];
    }

    public sealed record Panini([property: Range(0f, float.MaxValue)] float Distance = 1f, float Compression = 0f) : PanoramaProjection, IDomains<Panini> {
        public Angle Field { get; init; } = Angle.FromDegrees(60);

        public static Seq<DomainRule<Panini>> Domains { get; } = [DomainRule.Of((Panini held) => held.Field, static _ => Scale.Angle.Within(0d, double.Tau))];
    }

    public Fin<Projection> Of(Projection.Rectilinear rendering)
        => this switch {
            Rectilinear => rendering,
            Equirectangular => new Projection.Equirectangular(rendering.Extent),
            Cylindrical cylindrical => ViewWindow.Centered((float)cylindrical.Sweep.Radians, rendering.Extent)
                .Bind(window => window.Raised(cylindrical.Height))
                .Map(Projection (window) => new Projection.Cylindrical(rendering.Extent, window)),
            Equidistant equidistant => Projection.Equidistant.Validated(rendering.Extent, equidistant.Sweep).Map(static Projection (projection) => projection),
            Equisolid equisolid => new Projection.Equisolid(rendering.Extent, equisolid.Sweep, equisolid.FullTurn * (double)rendering.Extent.ShortSide / rendering.Extent.Width / 4d),
            MirrorBall => Projection.Equisolid.MirrorBall(rendering.Extent),
            Stereographic stereographic => Projection.Stereographic.Validated(rendering.Extent, stereographic.Sweep).Map(static Projection (projection) => projection),
            Panini panini => Projection.Panini.Validated(rendering.Extent, panini.Field, panini.Distance, panini.Compression).Map(static Projection (projection) => projection),
        };
}
