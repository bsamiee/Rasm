using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GrainNoise {
    internal static Fin<Picture> NormalScores(Picture scan, PixelExtent extent, double footprint)
        => PixelExtent.Validated(int.CreateSaturating(double.Ceiling(footprint)), int.CreateSaturating(double.Ceiling(extent.Height * footprint / extent.Width)))
            .Map(Picture (scaled) => new Picture.Filtered(
                scaled == extent ? scan : new Picture.Filtered(scan, new ImageFilter.Scale(scaled, footprint < extent.Width ? Sampling.Lanczos : Sampling.Linear)),
                new ImageFilter.NormalScores()));
}
