using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NoiseMasks {
    internal static IO<Unit> Ranked(CommandScope scope, (ProceduralField.NoiseMask Mask, PixelExtent Extent) state, MPSImage destination) {
        (ProceduralField.NoiseMask mask, PixelExtent extent) = state;
        int texels = extent.Width * extent.Height;
        int steps = int.Clamp((int)Noise_mask_limit.visits / texels, 1, (int)Noise_mask_limit.steps);
        return (from _ in IO.lift(Fault.Unless(
                    mask.Frames >= 1 && extent.Height % mask.Frames is 0 && mask.Deviation > 0f && mask.Persistence > 0f && texels <= (int)Noise_mask_limit.texels, ImagingReason.Range, mask))
                from ranks in scope.Scratch(extent)
                from ranked in toSeq(Range(0, 1 + (texels - 1) / steps)).IterM(round => scope.Dispatch(From(round * steps).Called("noise_mask_ranks") with {
                    GroupLimit = Some(new MTLSize(nint.MaxValue, 1, 1)),
                    Block = (extent.Width, extent.Height),
                    WorkUnits = (long)texels * (steps + 1),
                }, ranks, []))
                from placed in scope.Dispatch(From(0).Called("noise_mask_values"), destination, [ranks])
                select placed).Bracket();

        Parameters From(int first) => Parameters.Of(new Noise_mask_parameters {
            domain = (Noise_mask_domain_code)mask.Domain, frames = (uint)mask.Frames, seed = mask.Seed, first = (uint)first, steps = (uint)steps,
            spread = mask.Deviation, persistence = mask.Persistence,
        });
    }
}
