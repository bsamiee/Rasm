using System.ComponentModel;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Metal.Passes;

namespace Rasm.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PictureRelief {
    extension(Picture picture) {
        [Description("Regions of this picture, as the stones of a scanned wall, each with its area, its middle and its axis. Their pictures are drawn once something reads them")]
        public IO<RegionMap> Regions(MetalRenderer renderer, PixelExtent extent, RegionSearch search) => Found(renderer, picture, extent, search, search.Rule.Capacity.IfNone(1 << 12));

        [Description("This picture of heights in meters as storms leave it. Nothing runs until one of the pictures is drawn")]
        public ErodedRelief Eroded(PixelExtent extent, Erosion erosion) {
            Seq<imaging_erosion_role> written = [
                imaging_erosion_role.ground, imaging_erosion_role.runoff,
                .. (erosion.Color || erosion.Loose.Bind(static loose => loose.Color)).ToSeq().Map(static _ => imaging_erosion_role.soil), .. erosion.Sources.ToSeq().Map(static _ => imaging_erosion_role.crust),
            ];
            KernelRun run = Reliefs.Eroded(picture, extent, erosion, written);
            return new ErodedRelief(run.Values(), run.Values(1)) { Soil = Left(imaging_erosion_role.soil), Crust = Left(imaging_erosion_role.crust) };

            Option<Picture> Left(imaging_erosion_role role) => written.Map(static (held, output) => (Role: held, Output: output)).Find(row => row.Role == role).Map(row => run.Values(row.Output));
        }
    }

    private static IO<RegionMap> Found(MetalRenderer renderer, Picture values, PixelExtent extent, RegionSearch search, int most) {
        int capacity = int.Min(most, extent.Width * extent.Height) + 1;
        KernelRun found = Reliefs.Searched(values, extent, search, capacity, None, [imaging_region_role.numbers, imaging_region_role.regions, imaging_region_role.entries, imaging_region_role.counts],
            new KernelOutput.Picture(Channels: 1), KernelOutput.Rows.Of<imaging_region>(capacity), new KernelOutput.Picture(Channels: 1), KernelOutput.Rows.Of<uint>(extent.Height + 1));
        return from read in renderer.Measured((found.Rows(1).Read<imaging_region>(), found.Rows(3).Read<uint>()).Apply(static (regions, counts) => (Regions: regions, Counts: counts)).As())
               let entries = checked((int)read.Counts.Span[^1]) + 1
               from map in entries <= capacity || search.Rule.Capacity.IsSome
                   ? IO.pure(new RegionMap(extent, search, read.Regions[..int.Min(entries, capacity)]) {
                       Indices = Shown(imaging_region_role.indices), Names = found.Values(2, whole: true), Places = Shown(imaging_region_role.places),
                       Cuts = Shown(imaging_region_role.cuts), Lifts = Shown(imaging_region_role.lifts),
                   })
                   : Found(renderer, values, extent, search, entries - 1)
               select map;

        Picture Shown(imaging_region_role role) => Reliefs.Searched(values, extent, search, capacity, Some(found), [role], new KernelOutput.Picture(extent)).Values();
    }
}
