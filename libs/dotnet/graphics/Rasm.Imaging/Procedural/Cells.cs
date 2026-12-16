using System.Numerics;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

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
    public static HalftoneScreen Default { get; } = new(Angle.FromDegrees(45d), 0f, 0f);
    public static HalftoneScreen Cyan { get; } = new(Angle.FromDegrees(15d), 0f, 0f);
    public static HalftoneScreen Magenta { get; } = new(Angle.FromDegrees(75d), 0f, 0f);
    public static HalftoneScreen Yellow { get; } = new(Angle.Zero, 0f, 0f);

    public Matrix3x2 Frame(double pitch) => Matrix3x2.CreateScale((float)(1d / pitch)) * Matrix3x2.CreateRotation(-(float)Angle.Radians) with { Translation = new(U, V) };
}
