using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CellGrid(long Columns, long Rows) {
    public static CellGrid Fit(PixelExtent extent, double width, double height) {
        return new(Count(extent.Width, width), Count(extent.Height, height));

        static long Count(int pixels, double size) => (long)double.Clamp(double.Round(pixels / size, MidpointRounding.ToEven), 1d, pixels);
    }
}

[SmartEnum<string>]
public sealed partial class SpotFunction {
    public static readonly SpotFunction Round = new("round");
    public static readonly SpotFunction Ellipse = new("ellipse");
    public static readonly SpotFunction Diamond = new("diamond");
    public static readonly SpotFunction Square = new("square");
    public static readonly SpotFunction Line = new("line");
    public static readonly SpotFunction WavyLine = new("wavy-line");
    public static readonly SpotFunction Cross = new("cross");
}
