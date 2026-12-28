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
            Matching.Apply apply =>
                from fits in apply.Regions.Traverse(static Fin<Matching.Lattice> (region) => region.Transfer.Field is Matching.Lattice fit ? fit : Fault.Of(ImagingReason.Unsupported, region.Transfer.Field)).As()
                from fit in fits.Head.ToFin(Fault.Of(ImagingReason.Miscounted, nameof(Matching.Apply.Regions)))
                select Work.Draw((Match: apply, Fit: fit, Changes: apply.Regions.Map(static region => (Picture)new Picture.Retained(region.Transfer)).Strict()), extent, Applied),
        };

    private static IO<Unit> Fitted(CommandScope scope, Matching.Lattice match, MPSImage destination)
        => Planned(scope, match, [new imaging_match_region { references = (uint)match.References.Count }], [], match.Source, (imaging_match_role.changes, destination), [
            (imaging_match_role.mattes, match.Matte), .. match.References.Map(static (picture, index) => (imaging_match_role.references + (uint)index, new PlannedSource(picture))),
        ]);

    private static IO<Unit> Applied(CommandScope scope, (Matching.Apply Match, Matching.Lattice Fit, Seq<Picture> Changes) state, MPSImage destination)
        => Planned(scope, state.Fit, [.. state.Match.Regions.Map(static region => new imaging_match_region { change = region.Parameters(), anchors = (uint)region.Anchors.Count })],
            [.. state.Match.Regions.Bind(static region => region.Anchors).Map(static row => new Imaging_color_move { from = row.From, to = row.To, reach = row.Reach })],
            state.Match.Source, (imaging_match_role.picture, destination), [
                (imaging_match_role.kept, state.Match.Kept), .. state.Changes.Map(static (table, index) => (imaging_match_role.changes + (uint)index, new PlannedSource(table))),
                .. state.Match.Regions.Map(static (region, index) => (imaging_match_role.mattes + (uint)index, new PlannedSource(region.Matte))),
            ]);

    private static unsafe IO<Unit> Planned(
        CommandScope scope, Matching.Lattice fit, imaging_match_region[] regions, Imaging_color_move[] anchors, Picture source, (imaging_match_role Role, MPSImage Image) written,
        Seq<(imaging_match_role Role, PlannedSource Source)> read)
        => from extent in scope.Extent(source)
           from matched in scope.Record(nameof(Planners.imaging_match_plan), pins => new imaging_match {
               fit = new imaging_match_fit {
                   rounds = (uint)fit.Rounds, side = (uint)Matching.Lattice.Extent.Height, smoothing = (uint)fit.Smoothing, seed = fit.Seed,
                   adaptation = fit.Adaptation, span = fit.Span, clipping = fit.Clipping, peak = fit.Peak,
               },
               regions = pins.Of<imaging_match_region>(regions), region_count = (nuint)regions.Length, anchors = pins.Of<Imaging_color_move>(anchors), anchor_count = (nuint)anchors.Length,
           }, written, [(imaging_match_role.scene, source), .. read], size: extent)
           select matched;
}
