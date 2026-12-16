using System.Numerics;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CellGrid(long Columns, long Rows) {
    public static CellGrid Fit(PixelExtent extent, double width, double height) {
        return new(Count(extent.Width, width), Count(extent.Height, height));

        static long Count(int pixels, double size) => (long)double.Clamp(double.Round(pixels / size, MidpointRounding.ToEven), 1d, pixels);
    }

    public Fin<PixelPass> Means(PixelPass input)
        => (Columns, Rows) is (> 0L and <= int.MaxValue, > 0L and <= int.MaxValue)
            ? PixelExtent.Validated((int)Columns, (int)Rows).Map(PixelPass (cells) => new PixelPass.Generated(cells, new ProceduralField.CellMeans(input)))
            : Fault.Of(ImagingReason.Range, (Columns, Rows));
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
public sealed partial class Separation {
    public static readonly Separation Mono = new("mono");
    public static readonly Separation Process = new("process");
}

[SmartEnum<string>]
public sealed partial class GlyphColoring {
    public static readonly GlyphColoring Input = new("input");
    public static readonly GlyphColoring Text = new("text");
    public static readonly GlyphColoring PerCell = new("per-cell");
}

public sealed record HalftoneScreen(Angle Angle, float U, float V) {
    private const float ChannelScale = 4f;

    public static HalftoneScreen Default { get; } = new(Angle.FromDegrees(45d), 0f, 0f);
    public static HalftoneScreen Cyan { get; } = Default with { U = 0.193f * ChannelScale, V = 0.052f * ChannelScale };
    public static HalftoneScreen Magenta { get; } = Default with { U = 0.052f * ChannelScale, V = 0.193f * ChannelScale };
    public static HalftoneScreen Yellow { get; } = Default with { U = 0f, V = 0.2f * ChannelScale };
    public static HalftoneScreen Key { get; } = Default with { U = 0.1414f * ChannelScale, V = 0.1414f * ChannelScale };

    public Matrix3x2 Frame(double pitch) => Matrix3x2.CreateScale((float)(1d / pitch)) * Matrix3x2.CreateRotation((float)Angle.Radians) with { Translation = new(U, V) };
}
