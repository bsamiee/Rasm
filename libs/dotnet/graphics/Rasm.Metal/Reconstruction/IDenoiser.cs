using System.ComponentModel;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDenoiser : IDisposable {
    [Description("Cleans a picture of four half or float channels that Metal tracks, guides of its size beside it, on a queue of its own. Without an output of the same size and format it writes over the picture, "
        + "whose alpha stays. It ends when the GPU has let go of every texture, also when cancelled, and nothing else uses them until then")]
    public IO<Unit> Denoise(IMTLTexture picture, DenoiseFilter<IMTLTexture> filter, Option<IMTLTexture> output = default);

    [Description("How far a picture is read around a pixel, for cleaning it in windows that share one input scale")]
    public Fin<EffectReach> Reach(GuidePrefilter prefilter);
}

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
           from denoised in denoiser.Denoise(picture, filter, Some(output))
           from shown in direct ? unitIO : scope.Wrap(output).Bind(cleaned => scope.Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), destination, [cleaned]))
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
