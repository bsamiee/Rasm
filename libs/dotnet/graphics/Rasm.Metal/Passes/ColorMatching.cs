using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ColorMatching {
    internal static Fin<Work> Encode(Matching field, PixelExtent extent)
        => field switch {
            Matching.Lattice lattice => Fault.Unless(
                    extent == Matching.Lattice.Extent && !lattice.References.IsEmpty && lattice.Rounds is >= 1 and <= 256 && lattice.Smoothing is >= 0 and <= 64
                        && lattice.Adaptation is >= 0f and <= 1f && lattice.Span > 0f, ImagingReason.Range, lattice)
                .Map(_ => Work.Draw(lattice, new TensorImage(extent), Matched)),
            Matching.Apply apply =>
                (Fault.Unless(apply.Transfer.Field is Matching.Lattice, ImagingReason.Unsupported, apply.Transfer.Field),
                    Fault.Unless(
                        apply.Strength is >= 0f and <= 1f && apply.Tone is >= 0f and <= 1f && apply.Color is >= 0f and <= 1f && apply.Limit > 0f
                        && apply.NeutralProtection is >= 0f and <= 1f && apply.NeutralReach > 0f && apply.Protection is >= 0f and <= 1f && apply.ProtectedReach > 0f,
                        ImagingReason.Range, apply))
                .Apply(Work (_, _) => new Work.Kernel(Parameters.Of(apply.Parameters()).Called("color_match_applied", 4L),
                    [apply.Source, new PixelPass.Retained(apply.Transfer), apply.Kept.IfNone(Clear)])).As(),
        };

    private static IO<Unit> Matched(CommandScope scope, Matching.Lattice match, MPSImage destination) {
        return (from source in scope.Image(match.Source)
                from references in match.References.MapM(scope.Image)
                from curveExtent in IO.lift(PixelExtent.Validated(256, 1))
                from extent in IO.lift(PixelExtent.Validated((int)destination.Width, (int)destination.Height))
                from curve in scope.Scratch(curveExtent, 1)
                from first in scope.Scratch(extent)
                from settled in toSeq(Range(0, match.Rounds)).FoldM(first, (prior, round) =>
                    scope.Chain(extent, prior, (held, next) => Closer(round, source, references[round % references.Count], curve, held, next)))
                from smoothed in toSeq(Range(1, match.Smoothing)).FoldM(settled, (prior, _) =>
                    scope.Chain(extent, prior, (held, next) => scope.Dispatch("color_match_smoothed", next, [held], 7L)))
                from copied in scope.Copy(smoothed, destination, extent)
                select copied).Bracket();

        IO<Unit> Closer(int round, MPSImage source, MPSImage reference, MPSImage curve, MPSImage held, MPSImage next) {
            Parameters record = Parameters.Of(new Color_match_round {
                round = (uint)round, seed = match.Seed, adaptation = match.Adaptation, span = match.Span, clipping = match.Clipping,
            });
            return from measured in scope.Dispatch(record.Called("color_match_curve", 2L * 96L * 96L / 256L) with {
                       GroupLimit = Some(new MTLSize(nint.MaxValue, 1, 1)), Block = (256, 1),
                   }, curve, [source, reference, held])
                   from moved in scope.Dispatch(record.Called("color_match_displaced"), next, [held, curve])
                   select moved;
        }
    }
}
