using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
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
            Matching.Lattice lattice => Fault.Unless(extent == Matching.Lattice.Extent && !lattice.References.IsEmpty, ImagingReason.Range, lattice).Map(_ => Work.Operation(lattice, extent, Fitted)),
            Matching.Apply apply =>
                from fits in apply.Parts.Traverse(static Fin<Matching.Lattice> (row) => row.Changes.Field is Matching.Lattice fit ? fit : Fault.Of(ImagingReason.Unsupported, row.Changes.Field)).As()
                from fit in fits.Head.ToFin(Fault.Of(ImagingReason.Miscounted, nameof(Matching.Apply.Parts)))
                select Work.Operation((Work: apply, Fit: fit, Changes: apply.Parts.Map(static row => (Picture)new Picture.Retained(row.Changes)).Strict()), extent, Applied),
        };

    private static Fin<PlannedOperation> Fitted(Matching.Lattice match, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures)
        => Stated(match, [new imaging_match_region { references = (uint)match.References.Count }], [], match.Source, textures, imaging_match_role.changes, [
            (imaging_match_role.mattes, match.Matte), .. match.References.Map(static (picture, index) => (imaging_match_role.references + (uint)index, new PlannedSource(picture))),
        ]);

    private static Fin<PlannedOperation> Applied((Matching.Apply Work, Matching.Lattice Fit, Seq<Picture> Changes) state, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures)
        => Stated(state.Fit, [.. state.Work.Parts.Map(row => new imaging_match_region {
            change = new() {
                strength = row.Part.Strength, tone = row.Part.Tone, color = row.Part.Color, limit = state.Work.Match.Limit,
                neutral_protection = state.Work.Match.NeutralProtection, neutral_reach = state.Work.Match.NeutralReach,
                protected_color = new PaletteColor(state.Work.Match.ProtectedColor, 1f).Oklab, protected_reach = state.Work.Match.ProtectedReach, protection = state.Work.Match.Protection,
            },
            anchors = (uint)row.Part.Anchors.Count,
        })],
            [.. state.Work.Parts.Bind(static row => row.Part.Anchors).Map(static anchor => anchor.Move()).Map(static move => new Imaging_color_move { from = move.From, to = move.To, reach = move.Reach })],
            state.Work.Source, textures, imaging_match_role.picture, [
                (imaging_match_role.kept, state.Work.Kept), .. state.Changes.Map(static (table, index) => (imaging_match_role.changes + (uint)index, new PlannedSource(table))),
                .. state.Work.Parts.Map(static (row, index) => (imaging_match_role.mattes + (uint)index, new PlannedSource(row.Matte))),
            ]);

    private static unsafe Fin<PlannedOperation> Stated(
        Matching.Lattice fit, imaging_match_region[] regions, Imaging_color_move[] anchors, Picture source, Func<Picture, Fin<IMTLTexture>> textures, imaging_match_role written,
        Seq<(imaging_match_role Role, PlannedSource Source)> read)
        => textures(source).Bind(static scene => PixelExtent.Validated((int)scene.Width, (int)scene.Height)).Map(size => PlannedOperation.Of(nameof(Planners.imaging_match_plan), pins => new imaging_match {
            fit = new imaging_match_fit {
                rounds = (uint)fit.Rounds, side = (uint)Matching.Lattice.Extent.Height, smoothing = (uint)fit.Smoothing, seed = fit.Seed,
                adaptation = fit.Adaptation, span = fit.Span, clipping = fit.Clipping, peak = fit.Peak,
            },
            regions = pins.Of<imaging_match_region>(regions), region_count = (nuint)regions.Length, anchors = pins.Of<Imaging_color_move>(anchors), anchor_count = (nuint)anchors.Length,
        }, written, [(imaging_match_role.scene, source), .. read]) with { Size = size });
}
