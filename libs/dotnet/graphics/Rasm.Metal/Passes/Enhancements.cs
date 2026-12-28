using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Enhancements {
    internal static Fin<Work> Encode(Enhancement field, PixelExtent extent)
        => field switch {
            Enhancement.Veil veil => Fault.Unless(veil.Density is >= 0f and < float.PositiveInfinity, ImagingReason.Range, veil)
                .Map(Work (_) => new Work.Kernel(KernelRecord.Of(new Depth_veil { density = veil.Density }).Called(ShaderFunction.ImagingDepthVeil), [veil.Distances])),
        };
}
