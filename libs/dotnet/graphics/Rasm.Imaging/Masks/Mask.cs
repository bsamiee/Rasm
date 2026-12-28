using System.Numerics;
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

public sealed record MaskKey(PixelMeasure Measure) {
    public static MaskKey Alpha { get; } = new(PixelMeasure.Coverage);

    public static MaskKey Value { get; } = new(PixelMeasure.Red);

    public Vector3 Axis { get; init; } = Gamut.StandardRgb.Luminance;
    public Option<LevelRange> Levels { get; init; }
    public bool Stops { get; init; }
    public bool Outside { get; init; }
    public float Softness { get; init; }
    public bool Covering { get; init; }
    public Option<MaskKey> Or { get; init; }

    public static MaskKey Lightness(Gamut working) => new(PixelMeasure.Light) { Axis = working.Luminance, Covering = true };

    public static MaskKey Luminance(Gamut working, LevelRange levels) => new(PixelMeasure.Light) { Axis = working.Luminance, Levels = Some(levels) };

    public static MaskKey Clipping(LevelRange levels)
        => new(PixelMeasure.Least) {
            Levels = Some(levels with { High = float.PositiveInfinity }), Outside = true,
            Or = new MaskKey(PixelMeasure.Peak) { Levels = Some(new LevelRange(float.NegativeInfinity, float.BitDecrement(levels.High))), Outside = true },
        };

    public static MaskKey Rising(PixelMeasure measure, float from, float to)
        => new(measure) {
            Levels = Some(from <= to ? new LevelRange((from + to) * 0.5f, float.PositiveInfinity) : new LevelRange(float.NegativeInfinity, (from + to) * 0.5f)),
            Softness = float.Abs(to - from) * 0.5f,
        };
}

public sealed record Mask(MaskOperation Operation, MaskKey Key, Option<Picture> Matte, bool Inverted);
