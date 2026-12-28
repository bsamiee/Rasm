using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Reconstruction;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DenoisedPicture {
    internal static IO<Unit> Encode(CommandScope scope, Picture.Denoised pass, MPSImage source, MPSImage destination)
        => from denoiser in IO.lift(() => scope.Renderer.Denoiser)
           from extent in IO.lift(source.Dimensions)
           from picture in Mapped(scope, source, extent)
           from filter in pass.Filter.MapM(guide => Guide(scope, guide, extent))
           from committed in IO.lift(scope.Stream.CommitAndContinue)
           from outcome in IO.lift(() => denoiser.Denoise(new DenoiseRequest(picture, filter, pass.Quality) { MemoryBudgetMiB = pass.MemoryBudgetMiB }))
           from awaited in IO.lift(() => scope.Stream.Awaiting(() => outcome.RunSafe()))
           from cleaned in scope.Wrap(picture)
           from shown in cleaned.PixelFormat == destination.PixelFormat
               ? scope.Copy(cleaned, destination, extent) : scope.Dispatch("present_copy", destination, [cleaned])
           select shown;

    private static IO<IMTLTexture> Guide(CommandScope scope, Picture pass, PixelExtent extent)
        => from image in scope.Image(pass)
           from size in IO.lift(image.Dimensions)
           from matched in IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent)))
           from texture in image.Texture is { ParentTexture: null, Buffer.HazardTrackingMode: MTLHazardTrackingMode.Tracked } held ? IO.pure(held) : Mapped(scope, image, extent)
           select texture;

    private static IO<IMTLTexture> Mapped(CommandScope scope, MPSImage image, PixelExtent extent)
        => from flat in IO.lift(() => Fault.Unless(image.Texture is { TextureType: MTLTextureType.k2D, PixelFormat: MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA32Float },
               ImagingReason.Unsupported, (image.Texture.TextureType, image.PixelFormat)))
           from lease in IO.lift(() => scope.Renderer.Textures.Mapped(new TextureShape(extent, image.PixelFormat, MTLTextureUsage.ShaderRead)).Map(scope.Stream.Resources.Hold))
           from copied in scope.Stream.Blit(blit => blit.CopyFromTexture(image.Texture, 0, 0, default, new MTLSize(extent.Width, extent.Height, 1), lease.Texture, 0, 0, default))
           select lease.Texture;
}
