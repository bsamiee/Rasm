using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NoiseMasks {
    internal static IO<Unit> Ranked(CommandScope scope, (ProceduralField.NoiseMask Mask, PixelExtent Extent) state, MPSImage destination) {
        (ProceduralField.NoiseMask mask, PixelExtent extent) = state;
        int texels = extent.Width * extent.Height;
        int steps = int.Clamp((int)Noise_mask_limit.visits / texels, 1, (int)Noise_mask_limit.steps);
        return (from _ in IO.lift(Fault.Unless(
                    mask.Frames >= 1 && extent.Height % mask.Frames is 0 && mask.Deviation > 0f && mask.Persistence > 0f && texels <= (int)Noise_mask_limit.texels, ImagingReason.Range, mask))
                from begun in scope.Scratch(extent)
                from first in scope.DispatchSlots(Filling(0), begun, [None])
                from ranked in toSeq(Range(1, (texels - 1) / steps)).FoldM(begun, (prior, round) =>
                    scope.Chain(extent, prior, (read, write) => scope.Dispatch(Filling(round), write, [read])))
                from placed in scope.Dispatch(From(0).Called("noise_mask_values"), destination, [ranked])
                select placed).Bracket();

        KernelDispatch Filling(int round) => From(round * steps).Called("noise_mask_ranks") with {
            GroupLimit = Some(new MTLSize(nint.MaxValue, 1, 1)), Block = (extent.Width, extent.Height), WorkUnits = (long)texels * (steps + 2),
        };

        Parameters From(int first) => Parameters.Of(new Noise_mask_parameters {
            domain = (Noise_mask_domain_code)mask.Domain, frames = (uint)mask.Frames, seed = mask.Seed, first = (uint)first, steps = (uint)steps,
            spread = mask.Deviation, persistence = mask.Persistence,
        });
    }
}
