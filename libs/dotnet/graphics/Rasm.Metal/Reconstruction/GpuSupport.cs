using System.ComponentModel;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GpuSupport {
    [Description("Largest picture a renderer draws. A texture may be larger on some GPUs")]
    public required PixelExtent Largest { get; init; }

    [Description("Whether the renderer was given a denoiser, which no GPU brings by itself")]
    public bool Denoising { get; internal init; }

    [Description("Enlargement of one picture on its own")]
    public required Option<(float Least, float Most)> SpatialScaling { get; init; }

    [Description("Enlargement of a moving view from its depth and motion")]
    public required Option<(float Least, float Most)> TemporalScaling { get; init; }

    [Description("Enlargement of a noisy moving view that is cleaned on the way")]
    public required Option<(float Least, float Most)> DenoisedScaling { get; init; }

    [Description("Whether a frame can be made between two others")]
    public required bool FrameInterpolation { get; init; }

    [Description("Whether light of a few samples a pixel can be gathered and smoothed along its surfaces")]
    public required bool LightFiltering { get; init; }

    [Description("What a renderer on this GPU can run, asked without opening one. A GPU no renderer runs on is refused")]
    public static Fin<GpuSupport> Of(IMTLDevice device)
        => from runs in Fault.Unless(device.SupportsFamily(MTLGpuFamily.Metal4), MetalReason.Unsupported, device.Name)
           from largest in PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent)
           let read = Read(device)
           select new GpuSupport {
               Largest = largest, SpatialScaling = Within(read.enlargement), TemporalScaling = Within(read.temporal_enlargement), DenoisedScaling = Within(read.denoised_enlargement),
               FrameInterpolation = read.interpolation.metal3 is not 0u, LightFiltering = read.light_filter.metal3 is not 0u,
           };

    private static unsafe reconstruction_support Read(IMTLDevice device) => NativeMethods.reconstruction_support_read((void*)(nint)device.Handle);

    private static Option<(float Least, float Most)> Within(reconstruction_effect_support read) => read.metal3 is 0u ? None : Some((read.least_enlargement, read.most_enlargement));

    internal Fin<Unit> Accepts(Picture step)
        => step switch {
            Picture.Denoised => Fault.Unless(Denoising, MetalReason.NoDenoiser, nameof(Denoise)),
            Picture.Reconstructed { Method: var method } => Fault.Unless(method switch {
                ViewReconstruction.Spatial => SpatialScaling.IsSome,
                ViewReconstruction.Temporal { Guides.IsSome: var cleaned } => (cleaned ? DenoisedScaling : TemporalScaling).IsSome,
                ViewReconstruction.Interpolated => FrameInterpolation,
                ViewReconstruction.Accumulated => true,
                ViewReconstruction.Illuminated => LightFiltering,
            }, MetalReason.Unsupported, method.GetType().Name),
            _ => unit,
        };
}
