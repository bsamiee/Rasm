using System.ComponentModel;
using Metal;
using MetalFX;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ScaleRange(float Least, float Most) {
    public bool Holds(PixelExtent input, PixelExtent output) {
        return Within(output.Width, input.Width) && Within(output.Height, input.Height);

        bool Within(float into, float from) => into / from >= Least && into / from <= Most;
    }
}

public sealed record GpuSupport {
    [Description("Largest picture a renderer draws. A texture may be larger on some GPUs")]
    public required PixelExtent Largest { get; init; }

    [Description("Whether the renderer was given a denoiser, which no GPU brings by itself")]
    public bool Denoising { get; internal init; }

    [Description("Whether one picture can be enlarged on its own")]
    public required bool SpatialScaling { get; init; }

    [Description("Enlargement of a moving view from its depth and motion")]
    public required Option<ScaleRange> TemporalScaling { get; init; }

    [Description("Enlargement of a noisy moving view that is cleaned on the way")]
    public required Option<ScaleRange> DenoisedScaling { get; init; }

    [Description("Whether a frame can be made between two others")]
    public required bool FrameInterpolation { get; init; }

    [Description("What a renderer on this GPU can run, asked without opening one. A GPU no renderer runs on is refused")]
    public static Fin<GpuSupport> Of(IMTLDevice device)
        => from runs in Fault.Unless(device.SupportsFamily(MTLGpuFamily.Metal4), MetalReason.Unsupported, device.Name)
           from largest in PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent)
           select new GpuSupport {
               Largest = largest,
               SpatialScaling = MTLFXSpatialScalerDescriptor.SupportsDevice(device),
               TemporalScaling = MTLFXTemporalScalerDescriptor.SupportsDevice(device)
                   ? Some(new ScaleRange(MTLFXTemporalScalerDescriptor.GetSupportedInputContentMinScale(device), MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(device)))
                   : None,
               DenoisedScaling = MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(device)
                   ? Some(new ScaleRange(
                       MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMinScale(device), MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMaxScale(device)))
                   : None,
               FrameInterpolation = MTLFXFrameInterpolatorDescriptor.SupportsDevice(device),
           };

    internal Fin<Unit> Accepts(Picture step)
        => step switch {
            Picture.Denoised => Fault.Unless(Denoising, MetalReason.NoDenoiser, nameof(Denoise)),
            Picture.Upscaled { Method: var method } => Fault.Unless(method switch {
                UpscaleMethod.Spatial => SpatialScaling,
                UpscaleMethod.Temporal => TemporalScaling.IsSome,
                UpscaleMethod.TemporalDenoised => DenoisedScaling.IsSome,
                UpscaleMethod.Interpolated => FrameInterpolation,
                UpscaleMethod.Accumulated => true,
            }, MetalReason.Unsupported, method.GetType().Name),
            _ => unit,
        };
}
