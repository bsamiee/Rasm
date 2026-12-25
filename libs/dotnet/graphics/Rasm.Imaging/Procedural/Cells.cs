using System.Numerics;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class SpotFunction {
    public static readonly SpotFunction Round = new("round", metal_spot_function_code.round);
    public static readonly SpotFunction Ellipse = new("ellipse", metal_spot_function_code.ellipse);
    public static readonly SpotFunction Diamond = new("diamond", metal_spot_function_code.diamond);
    public static readonly SpotFunction Square = new("square", metal_spot_function_code.square);
    public static readonly SpotFunction Line = new("line", metal_spot_function_code.line);
    public static readonly SpotFunction WavyLine = new("wavy-line", metal_spot_function_code.wavy_line);
    public static readonly SpotFunction Cross = new("cross", metal_spot_function_code.cross);

    public metal_spot_function_code Code { get; }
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

public sealed record HalftoneScreen(Angle Angle, float U = 0f, float V = 0f) {
    public static HalftoneScreen Default { get; } = new(Angle.FromDegrees(45d));
    public static HalftoneScreen Cyan { get; } = new(Angle.FromDegrees(15d));
    public static HalftoneScreen Magenta { get; } = new(Angle.FromDegrees(75d));
    public static HalftoneScreen Yellow { get; } = new(Angle.Zero);

    public Matrix3x2 Frame(double pitch) => Matrix3x2.CreateScale((float)(1d / pitch)) * Matrix3x2.CreateRotation(-(float)Angle.Radians) with { Translation = new(U, V) };
}
