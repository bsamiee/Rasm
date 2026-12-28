using System.ComponentModel;
using Metal;
using MetalFX;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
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
    [Description("Longest side of a picture in pixels")]
    public required int LargestSide { get; init; }

    [Description("Whether the renderer was given a denoiser")]
    public required bool Denoising { get; init; }

    [Description("Whether one picture can be enlarged on its own")]
    public required bool SpatialScaling { get; init; }

    [Description("Enlargement of a moving view from its depth and motion")]
    public required Option<ScaleRange> TemporalScaling { get; init; }

    [Description("Enlargement of a noisy moving view that is cleaned on the way")]
    public required Option<ScaleRange> DenoisedScaling { get; init; }

    [Description("Whether a frame can be made between two others")]
    public required bool FrameInterpolation { get; init; }

    internal static GpuSupport Of(IMTLDevice device, bool denoising)
        => new() {
            LargestSide = TexturePool.MaximumExtent,
            Denoising = denoising,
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
