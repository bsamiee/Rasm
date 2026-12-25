using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Atmospheres {
    // --- [TABLES]

    internal static Fin<Work> Encode(ProceduralField.AirTable table)
        => table.Kind.Switch<shader_sky_air, Fin<Work>>(
            table.Air,
            depths: static air => new Work.Kernel(Parameters.Of(air.medium).Called("atmosphere_optical_depth", 64L)),
            scattering: static air => Table(air, AirTableKind.Depths)
                .Map<Work>(depths => new Work.Kernel(Parameters.Of(air.medium).Called("atmosphere_multiple_scattering", 32L * 32L), [depths])),
            radiance: static air => (Table(air, AirTableKind.Depths), Table(air, AirTableKind.Scattering))
                .Apply(Work (depths, scattered) => new Work.Kernel(Parameters.Of(air).Called("clear_sky_scattering", air.samples), [depths, scattered])).As());

    private static Fin<PixelPass> Table(shader_sky_air air, AirTableKind kind)
        => PixelExtent.Validated(kind.Width, kind.Height).Map(PixelPass (size) => new PixelPass.Generated(size, new ProceduralField.AirTable(kind == AirTableKind.Radiance ? air : new() { medium = air.medium }, kind)));

    // --- [PICTURES]

    internal static Fin<Work> Encode(ProceduralField.ClearSky sky, PixelExtent extent)
        => (Table(sky.Air, AirTableKind.Radiance), Table(sky.Air, AirTableKind.Depths)).Apply((radiance, depths) => {
            float sine = float.Sin(sky.Air.solar_radius);
            float area = float.Pi * sine * sine * (1f - sky.Limb / 3f);
            KernelDispatch drawn = KernelPrograms.Kernel(new shader_clear_sky {
                camera = sky.Camera.Parameters(), sun = sky.Air.sun, solar_radiance = sky.Air.irradiance / area, exposure = 1f, encoding = metal_display_encoding.linear_srgb,
                solar_radius = sky.Air.solar_radius, limb_darkening = sky.Limb, observer_radius = sky.Air.medium.planet_radius + sky.Air.altitude, output_limit = float.MaxValue,
            }, 8L) with { Companion = Bytes(sky.Air.medium) };
            return Work.Draw((radiance, depths, Drawn: drawn.Parameters, drawn.Companion), new TensorImage(extent), static (scope, state, destination) =>
                from light in scope.Image(state.radiance)
                from depth in scope.Image(state.depths)
                from written in scope.DispatchSlots(state.Drawn.Called("clear_sky", 8L) with { Companion = state.Companion }, destination, [Some(light), None, Some(depth)])
                select written);
        }).As();

    internal static Fin<Work> Encode(ProceduralField.CloudDeck layer, PixelExtent extent)
        => (Table(layer.Air, AirTableKind.Depths), Table(layer.Air, AirTableKind.Scattering)).Apply((depths, scattered) => Work.Draw(
            (layer, depths, scattered), new TensorImage(extent), static (scope, state, destination) =>
                from depth in scope.Image(state.depths)
                from light in scope.Image(state.scattered)
                from surfaces in scope.Image(state.layer.Depth)
                from shade in Shaded(scope, state.layer.Clouds, state.layer.Air, state.layer.Cells)
                from drawn in (Parameters.Of(state.layer.Clouds).Called("cloud_layer", (long)state.layer.Clouds.march.samples * (state.layer.Clouds.near_steps + 3L)) with { Companion = Bytes(state.layer.Air) })
                    .Encode(scope.Stream, destination.Texture, [Some(shade), Some(depth.Texture), Some(light.Texture), Some(surfaces.Texture)], inlineWeights: Words(state.layer.Camera.Metric()))
                select drawn)).As();

    internal static Fin<Work> Encode(ProceduralField.AirLayer layer, PixelExtent extent)
        => (Table(layer.Air, AirTableKind.Depths), Table(layer.Air, AirTableKind.Scattering)).Apply((depths, scattered) => Work.Draw(
            (layer, depths, scattered), new TensorImage(extent, 8), static (scope, state, destination) =>
                (from depth in scope.Image(state.depths)
                 from light in scope.Image(state.scattered)
                 from surfaces in scope.Image(state.layer.Depth)
                 from slices in Fourier.Slices(scope, destination)
                 from shade in state.layer.Clouds.Traverse(clouds => Shaded(scope, clouds, state.layer.Air, state.layer.Cells)).As()
                 from drawn in (Parameters.Of(state.layer.Clouds.IfNone(default(metal_cloud_layer))).Called("air_layer", state.layer.Air.samples * 4L) with { Companion = Bytes(state.layer.Air) })
                     .Encode(scope.Stream, slices[0].Texture, [Some(slices[1].Texture), None, Some(surfaces.Texture), Some(depth.Texture), Some(light.Texture), shade],
                         inlineWeights: Words(state.layer.Camera.Metric()))
                 select drawn).Bracket())).As();

    internal static Work Encode(ProceduralField.Slice slice, PixelExtent extent)
        => Work.Draw((slice.Table, slice.Index, extent), new TensorImage(extent), static (scope, state, destination) =>
            scope.Image(state.Table).Bind(table => Fourier.Slices(scope, table)).Bind(slices => scope.Copy(slices[state.Index], destination, state.extent)).Bracket());

    // --- [SHADOWS]

    private static IO<IMTLTexture> Shaded(CommandScope scope, metal_cloud_layer clouds, shader_sky_air air, int cells)
        => from shade in scope.Rented(() => new() {
               TextureType = MTLTextureType.k3D, PixelFormat = MTLPixelFormat.RGBA16Float, Width = (nuint)cells, Height = (nuint)(cells / 4), Depth = (nuint)cells,
               StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
           })
           from filled in (Parameters.Of(clouds).Called("cloud_shading", 4L * clouds.shadow_steps) with { Companion = Bytes(air) }).Encode(scope.Stream, shade, [])
           select shade;

    private static ReadOnlyMemory<byte> Bytes<T>(T record) where T : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in record)).ToArray();

    private static ReadOnlyMemory<float> Words(metal_depth_view view) => MemoryMarshal.Cast<metal_depth_view, float>(new ReadOnlySpan<metal_depth_view>(in view)).ToArray();
}
