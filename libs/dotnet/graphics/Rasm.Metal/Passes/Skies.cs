using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Skies {
    internal static Work Encode(ProceduralField.SkyProfile profile, PixelExtent extent)
        => Work.Draw(profile, extent, static (scope, held, destination)
            => Found(scope, (imaging_sky_role.profile, destination), new imaging_sky { band = held.Band }, held.Input, [(imaging_sky_role.matte, held.Matte)]));

    internal static Work Encode(ProceduralField.SkyKey sky, PixelExtent extent)
        => Work.Draw(sky, extent, static (scope, held, destination)
            => Found(scope, (imaging_sky_role.sky, destination), new imaging_sky { band = 1f, retention = held.ReachRetention }, held.Input, [
                (imaging_sky_role.matte, held.Matte), (imaging_sky_role.profile, Some(held.Profile)),
            ]));

    private static IO<Unit> Found(
        CommandScope scope, (imaging_sky_role Role, MPSImage Image) written, imaging_sky asked, Picture input, Seq<(imaging_sky_role Role, Option<Picture> Picture)> beside)
        => from picture in scope.Image(input)
           from extent in picture.Colored
           from read in beside.MapM(row => row.Picture.Traverse(scope.Image).As().Map(image => ((uint)row.Role, image)))
           from found in scope.Record(nameof(Planners.imaging_sky_plan), _ => asked, extent, ((uint)written.Role, written.Image), ((uint)imaging_sky_role.picture, Some(picture)).Cons(read))
           select found;
}

internal static class Atmospheres {
    // --- [TABLES]

    internal static Fin<Work> Encode(ProceduralField.AirTable table)
        => table.Kind.Switch(
            table.Air,
            depths: static air => new Work.Kernel(KernelRecord.Of(air.medium).Called(ShaderFunction.AtmosphereOpticalDepth)),
            scattering: static air => Table(air, AirTableKind.Depths)
                .Map<Work>(depths => new Work.Kernel(KernelRecord.Of(air.medium).Called(ShaderFunction.AtmosphereMultipleScattering), [depths])),
            radiance: static air => (Table(air, AirTableKind.Depths), Table(air, AirTableKind.Scattering))
                .Apply(Work (depths, scattered) => new Work.Kernel(KernelRecord.Of(air).Called(ShaderFunction.ClearSkyScattering), [depths, scattered])).As());

    private static Fin<Picture> Table(shader_sky_air air, AirTableKind kind)
        => PixelExtent.Validated(kind.Width, kind.Height).Map(Picture (size) => new Picture.Generated(size, new ProceduralField.AirTable(kind == AirTableKind.Radiance ? air : new() { medium = air.medium }, kind)));

    // --- [PICTURES]

    internal static Fin<Work> Encode(ProceduralField.ClearSky sky, PixelExtent extent)
        => (Table(sky.Air, AirTableKind.Radiance), Table(sky.Air, AirTableKind.Depths)).Apply((radiance, depths) => {
            float sine = float.Sin(sky.Air.solar_radius);
            float area = float.Pi * sine * sine * (1f - sky.Limb / 3f);
            KernelRecord drawn = KernelRecord.Of(new shader_clear_sky {
                camera = sky.Camera.Parameters(), sun = sky.Air.sun, solar_radiance = sky.Air.irradiance / area, exposure = 1f,
                solar_radius = sky.Air.solar_radius, limb_darkening = sky.Limb, observer_radius = sky.Air.medium.planet_radius + sky.Air.altitude, output_limit = float.MaxValue,
            }).Called(ShaderFunction.ClearSky) with { Buffers = [KernelRecord.Rows(sky.Air.medium)] };
            return Work.Draw((radiance, depths, Drawn: drawn), extent, static (scope, state, destination) =>
                from light in scope.Image(state.radiance)
                from depth in scope.Image(state.depths)
                from written in scope.Dispatch(state.Drawn, destination, [Some(light), None, Some(depth)])
                select written);
        }).As();

    internal static Fin<Work> Encode(ProceduralField.CloudDeck layer, PixelExtent extent)
        => (Table(layer.Air, AirTableKind.Depths), Table(layer.Air, AirTableKind.Scattering)).Apply((depths, scattered) => Work.Draw(
            (layer, depths, scattered), extent, static (scope, state, destination) =>
                from depth in scope.Image(state.depths)
                from light in scope.Image(state.scattered)
                from surfaces in scope.Image(state.layer.Depth)
                from shade in Shaded(scope, state.layer.Clouds, state.layer.Air, state.layer.Cells)
                from drawn in (KernelRecord.Of(state.layer.Clouds).Called(ShaderFunction.CloudLayer) with { Buffers = [KernelRecord.Rows(state.layer.Air), KernelRecord.Rows(state.layer.Camera.Metric())] })
                    .Encode(scope.Stream, [Some(destination.Texture), Some(shade), Some(depth.Texture), Some(light.Texture), Some(surfaces.Texture)])
                select drawn)).As();

    internal static Fin<Work> Encode(ProceduralField.AirLayer layer, PixelExtent extent)
        => (Table(layer.Air, AirTableKind.Depths), Table(layer.Air, AirTableKind.Scattering)).Apply((depths, scattered) => Work.Draw(
            (layer, depths, scattered), extent, static (scope, state, destination) =>
                (from depth in scope.Image(state.depths)
                 from light in scope.Image(state.scattered)
                 from surfaces in scope.Image(state.layer.Depth)
                 from slices in scope.Slices(destination)
                 from shade in state.layer.Clouds.Traverse(clouds => Shaded(scope, clouds, state.layer.Air, state.layer.Cells)).As()
                 from drawn in (KernelRecord.Of(state.layer.Clouds.IfNone(default(metal_cloud_layer))).Called(ShaderFunction.AirLayer) with { Buffers = [KernelRecord.Rows(state.layer.Air), KernelRecord.Rows(state.layer.Camera.Metric())] })
                     .Encode(scope.Stream, [Some(slices[0].Texture), Some(slices[1].Texture), None, Some(surfaces.Texture), Some(depth.Texture), Some(light.Texture), shade])
                 select drawn).Bracket(), channels: 8)).As();

    internal static Work Encode(ProceduralField.Slice slice, PixelExtent extent)
        => Work.Draw((slice.Table, slice.Index, extent), extent, static (scope, state, destination) =>
            scope.Image(state.Table).Bind(scope.Slices).Bind(slices => scope.Copy(slices[state.Index], destination, state.extent)).Bracket());

    // --- [SHADOWS]

    private static IO<IMTLTexture> Shaded(CommandScope scope, metal_cloud_layer clouds, shader_sky_air air, int cells)
        => from shade in scope.Rented(() => new() {
            TextureType = MTLTextureType.k3D, PixelFormat = MTLPixelFormat.RGBA16Float, Width = (nuint)cells, Height = (nuint)(cells / 4), Depth = (nuint)cells,
            StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
        })
           from filled in (KernelRecord.Of(clouds).Called(ShaderFunction.CloudShading) with { Buffers = [KernelRecord.Rows(air)] }).Encode(scope.Stream, [Some(shade)])
           select shade;
}
