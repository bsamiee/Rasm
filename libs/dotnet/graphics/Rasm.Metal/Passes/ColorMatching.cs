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
            Matching.Apply { Transfer.Field: Matching.Lattice fit } apply => Work.Draw((Match: apply, Fit: fit, Changes: (Picture)new Picture.Retained(apply.Transfer)), extent, Applied),
            Matching.Apply apply => Fault.Of(ImagingReason.Unsupported, apply.Transfer.Field),
        };

    private static IO<Unit> Fitted(CommandScope scope, Matching.Lattice match, MPSImage destination)
        => Planned(scope, match, default, match.Source, (imaging_match_role.changes, destination),
            match.References.Map(static (picture, index) => (imaging_match_role.references + (uint)index, new PlannedSource(picture))));

    private static IO<Unit> Applied(CommandScope scope, (Matching.Apply Match, Matching.Lattice Fit, Picture Changes) state, MPSImage destination)
        => Planned(scope, state.Fit, state.Match.Parameters(), state.Match.Source, (imaging_match_role.picture, destination),
            [(imaging_match_role.changes, state.Changes), (imaging_match_role.kept, state.Match.Kept)]);

    private static unsafe IO<Unit> Planned(
        CommandScope scope, Matching.Lattice fit, Color_match change, Picture source, (imaging_match_role Role, MPSImage Image) written, Seq<(imaging_match_role Role, PlannedSource Source)> read)
        => from extent in scope.Extent(source)
           from matched in scope.Record(nameof(Planners.imaging_match_plan), pins => new imaging_match {
               fit = new imaging_match_fit {
                   rounds = (uint)fit.Rounds, side = (uint)Matching.Lattice.Extent.Height, smoothing = (uint)fit.Smoothing, seed = fit.Seed,
                   adaptation = fit.Adaptation, span = fit.Span, clipping = fit.Clipping, peak = fit.Peak,
               },
               regions = pins.Of<imaging_match_region>(new[] { new imaging_match_region { change = change, references = (uint)fit.References.Count } }), region_count = 1,
           }, written, [(imaging_match_role.scene, source), .. read], size: extent)
           select matched;
}
