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
        int steps = int.Clamp((int)Noise_mask_limit.visits / texels - 1, 1, (int)Noise_mask_limit.steps);
        Noise_mask_parameters parameters = new() {
            domain = mask.Domain, frames = (uint)mask.Frames, seed = mask.Seed, spread = mask.Deviation, persistence = mask.Persistence,
        };
        return (from _ in IO.lift(Fault.Unless(
                    mask.Frames >= 1 && extent.Height % mask.Frames is 0 && mask.Deviation > 0f && mask.Persistence > 0f && texels <= (int)Noise_mask_limit.texels, ImagingReason.Range, mask))
                from ranks in scope.Scratch(extent)
                from ranked in toSeq(Enumerable.Sequence(0, texels - 1, steps))
                    .Map(first => parameters with { first = (uint)first, steps = (uint)int.Min(steps, texels - first) })
                    .IterM(batch => scope.Dispatch(Parameters.Of(batch).Called("noise_mask_ranks", texels * (batch.steps + 1L)) with {
                        Collective = Some(new ThreadgroupShape(new MTLSize((nint)Noise_mask_limit.threads, 1, 1))),
                        Block = (extent.Width, extent.Height),
                    }, ranks, []))
                from placed in scope.Dispatch(Parameters.Of(parameters).Called("noise_mask_values"), destination, [ranks])
                select placed).Bracket();
    }
}
