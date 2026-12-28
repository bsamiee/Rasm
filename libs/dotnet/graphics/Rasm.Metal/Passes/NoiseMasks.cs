using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NoiseMasks {
    internal static IO<Unit> Ranked(CommandScope scope, (ProceduralField.NoiseMask Mask, PixelExtent Extent) state, MPSImage destination) {
        (ProceduralField.NoiseMask mask, PixelExtent extent) = state;
        int texels = extent.Width * extent.Height;
        int steps = int.Clamp((int)Noise_mask_limit.visits / texels - 1, 1, (int)Noise_mask_limit.steps);
        Noise_mask_parameters parameters = new() {
            domain = mask.Domain, frames = (uint)mask.Frames, seed = mask.Seed, spread = mask.Deviation, persistence = mask.Persistence,
        };
        return (from _ in IO.lift(Fault.Unless(
                    mask.Frames >= 1 && extent.Height % mask.Frames is 0 && mask.Deviation > 0f && mask.Persistence > 0f && texels <= (int)Noise_mask_limit.texels, ImagingReason.Range, mask))
                from ranks in scope.Scratch(extent)
                from ranked in toSeq(Enumerable.Sequence(0, texels - 1, steps))
                    .Map(first => parameters with { first = (uint)first, steps = (uint)int.Min(steps, texels - first) })
                    .IterM(batch => scope.Dispatch(KernelRecord.Of(batch).Called(ShaderFunction.NoiseMaskRanks) with {
                        Grid = KernelGrid.Groups(1),
                    }, ranks, []))
                from placed in scope.Dispatch(KernelRecord.Of(parameters).Called(ShaderFunction.NoiseMaskValues), destination, [ranks])
                select placed).Bracket();
    }
}
