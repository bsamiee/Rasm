using System.Buffers.Binary;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MaskOperation {
    public static readonly MaskOperation Add = new("add");
    public static readonly MaskOperation Subtract = new("subtract");
    public static readonly MaskOperation Multiply = new("multiply");
}

public closed record MaskKey {
    public sealed record Alpha : MaskKey;
    public sealed record Lightness(Gamut Working) : MaskKey;
    public sealed record Luminance(Gamut Working, LevelRange Levels) : MaskKey;
    public sealed record Clipping(LevelRange Levels) : MaskKey;
}

public sealed record Mask(MaskOperation Operation, MaskKey Key, Option<Picture> Matte, bool Inverted);
