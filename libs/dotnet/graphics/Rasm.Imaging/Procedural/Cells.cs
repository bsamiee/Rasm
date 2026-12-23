using System.Numerics;
using System.Text.Json;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class SpotFunction {
    public static readonly SpotFunction Round = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Round)));
    public static readonly SpotFunction Ellipse = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Ellipse)));
    public static readonly SpotFunction Diamond = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Diamond)));
    public static readonly SpotFunction Square = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Square)));
    public static readonly SpotFunction Line = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Line)));
    public static readonly SpotFunction WavyLine = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(WavyLine)));
    public static readonly SpotFunction Cross = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Cross)));
}

[SmartEnum<string>]
public sealed partial class Separation {
    public static readonly Separation Mono = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Mono)));
    public static readonly Separation Process = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Process)));
}

[SmartEnum<string>]
public sealed partial class GlyphColoring {
    public static readonly GlyphColoring Input = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Input)));
    public static readonly GlyphColoring Text = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Text)));
    public static readonly GlyphColoring PerCell = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(PerCell)));
}

public sealed record HalftoneScreen(Angle Angle, float U = 0f, float V = 0f) {
    public static HalftoneScreen Default { get; } = new(Angle.FromDegrees(45d));
    public static HalftoneScreen Cyan { get; } = new(Angle.FromDegrees(15d));
    public static HalftoneScreen Magenta { get; } = new(Angle.FromDegrees(75d));
    public static HalftoneScreen Yellow { get; } = new(Angle.Zero);

    public Matrix3x2 Frame(double pitch) => Matrix3x2.CreateScale((float)(1d / pitch)) * Matrix3x2.CreateRotation(-(float)Angle.Radians) with { Translation = new(U, V) };
}
