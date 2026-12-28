using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ColorMatching {
    internal static Fin<Work> Encode(Matching field, PixelExtent extent)
        => field switch {
            Matching.Lattice lattice => Fault.Unless(extent == Matching.Lattice.Extent && !lattice.References.IsEmpty, ImagingReason.Range, lattice).Map(_ => Work.Draw(lattice, extent, Fitted)),
            Matching.Apply { Transfer.Field: Matching.Lattice fit } apply => Work.Draw((Match: apply, Fit: fit), extent, Applied),
            Matching.Apply apply => Fault.Of(ImagingReason.Unsupported, apply.Transfer.Field),
        };

    private static IO<Unit> Fitted(CommandScope scope, Matching.Lattice match, MPSImage destination)
        => from source in scope.Image(match.Source)
           from references in match.References.MapM(scope.Image)
           from fitted in Planned(scope, match, default, source, (imaging_match_role.changes, destination),
               references.Map(static (picture, index) => ((uint)imaging_match_role.references + (uint)index, Some(picture))))
           select fitted;

    private static IO<Unit> Applied(CommandScope scope, (Matching.Apply Match, Matching.Lattice Fit) state, MPSImage destination)
        => from source in scope.Image(state.Match.Source)
           from changes in scope.Image(new Picture.Retained(state.Match.Transfer))
           from kept in state.Match.Kept.Traverse(scope.Image).As()
           from applied in Planned(scope, state.Fit, state.Match.Parameters(), source, (imaging_match_role.picture, destination),
               [((uint)imaging_match_role.changes, Some(changes)), ((uint)imaging_match_role.kept, kept)])
           select applied;

    private static unsafe IO<Unit> Planned(
        CommandScope scope, Matching.Lattice fit, Color_match change, MPSImage source, (imaging_match_role Role, MPSImage Image) written, Seq<(uint Role, Option<MPSImage> Image)> read)
        => from extent in IO.lift(source.Dimensions)
           from matched in scope.Record(nameof(Planners.imaging_match_plan), pins => new imaging_match {
               fit = new imaging_match_fit {
                   rounds = (uint)fit.Rounds, side = (uint)Matching.Lattice.Extent.Height, smoothing = (uint)fit.Smoothing, seed = fit.Seed,
                   adaptation = fit.Adaptation, span = fit.Span, clipping = fit.Clipping, peak = fit.Peak,
               },
               regions = pins.Of<imaging_match_region>(new[] { new imaging_match_region { change = change, references = (uint)fit.References.Count } }), region_count = 1,
           }, extent, ((uint)written.Role, written.Image), ((uint)imaging_match_role.scene, Some(source)).Cons(read))
           select matched;
}
