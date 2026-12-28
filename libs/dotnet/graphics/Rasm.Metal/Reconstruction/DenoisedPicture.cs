using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Reconstruction;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DenoisedPicture {
    internal static IO<Unit> Encode(CommandScope scope, Picture.Denoised pass, MPSImage source, MPSImage destination)
        => from denoiser in IO.lift(() => scope.Renderer.Denoiser)
           from picture in Tracked(scope, source)
           from filter in pass.Filter.MapM(guide => scope.Image(guide).Bind(image => Tracked(scope, image)))
           let direct = destination.Texture.HazardTrackingMode is MTLHazardTrackingMode.Tracked && destination.PixelFormat == picture.PixelFormat
           from output in direct ? IO.pure(destination.Texture) : Beside(scope, picture)
           from committed in IO.lift(scope.Stream.CommitAndContinue)
           from written in scope.Stream.Joined()
           from denoised in denoiser.Denoise(new DenoiseRequest(picture, filter, pass.Quality) { Output = Some(output), MemoryBudgetMiB = pass.MemoryBudgetMiB })
           from shown in direct ? unitIO : scope.Wrap(output).Bind(cleaned => scope.Dispatch(new KernelRecord(ShaderFunction.PresentCopy), destination, [cleaned]))
           select shown;

    private static IO<IMTLTexture> Tracked(CommandScope scope, MPSImage image)
        => image.Texture is { HazardTrackingMode: MTLHazardTrackingMode.Tracked } tracked
            ? IO.pure(tracked)
            : from copy in Beside(scope, image.Texture)
              from wrapped in scope.Wrap(copy)
              from extent in IO.lift(image.Dimensions)
              from copied in scope.Copy(image, wrapped, extent)
              select copy;

    private static IO<IMTLTexture> Beside(CommandScope scope, IMTLTexture texture)
        => scope.Rented(() => new() {
            PixelFormat = texture.PixelFormat, Width = texture.Width, Height = texture.Height, StorageMode = MTLStorageMode.Private,
            Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
        });
}
