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

[SmartEnum<string>]
public sealed partial class GlyphFont {
    public static readonly GlyphFont Menlo = new("Menlo-Regular");
    public static readonly GlyphFont Monaco = new("Monaco");
    public static readonly GlyphFont Courier = new("Courier");
    public static readonly GlyphFont AndaleMono = new("AndaleMono");
    public static readonly GlyphFont Helvetica = new("Helvetica");
    public static readonly GlyphFont TimesNewRoman = new("TimesNewRomanPSMT");
    public static readonly GlyphFont SnellRoundhand = new("SnellRoundhand");
    public static readonly GlyphFont Zapfino = new("Zapfino");
}
