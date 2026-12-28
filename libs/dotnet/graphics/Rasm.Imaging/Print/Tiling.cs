using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Tiling : ProceduralField {
    public sealed record CellMeans(PixelPass Input) : Tiling {
        public static Fin<PixelPass.Generated> Fit(PixelPass input, PixelExtent extent, double width, double height) {
            return from pitch in Fault.Unless(width >= 0d && height >= 0d, ImagingReason.Range, (width, height))
                   from size in PixelExtent.Validated(Count(extent.Width, width), Count(extent.Height, height))
                   select new PixelPass.Generated(size, new CellMeans(input));

            static int Count(int pixels, double pitch) => pitch is 0d ? pixels : int.Clamp(int.CreateSaturating(double.Round(pixels / pitch, MidpointRounding.ToEven)), 1, pixels);
        }
    }
}
