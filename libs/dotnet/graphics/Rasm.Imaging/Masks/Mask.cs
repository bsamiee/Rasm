using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MaskOperation {
    public static readonly MaskOperation Add = new("add");
    public static readonly MaskOperation Subtract = new("subtract");
    public static readonly MaskOperation Multiply = new("multiply");
}

[Description("What a mask measures in its picture, and how much of it that covers")]
public sealed record MaskKey(imaging_measure Measure) {
    public static MaskKey Alpha { get; } = new(imaging_measure.coverage);

    [Description("First channel as a matte or a drawn stroke holds it")]
    public static MaskKey Value { get; } = new(imaging_measure.red);

    [Description("Share of each channel in light, or the direction a place or a normal is measured along")]
    public Vector3 Axis { get; init; } = Gamut.StandardRgb.Luminance;
    [Description("Values that are covered, in the unit of the measure. None takes the value itself as coverage")]
    public Option<LevelRange> Levels { get; init; }
    [Description("Levels and softness count in stops of light")]
    public bool Stops { get; init; }
    [Description("Covers what lies beyond the levels")]
    public bool Outside { get; init; }
    [Description("Half the width of the edge at each level, in the unit of the measure")]
    public float Softness { get; init; }
    [Description("Light counts as far as it covers, as in a matte drawn on clear ground")]
    public bool Covering { get; init; }
    [Description("Another key of the same picture, which covers as well")]
    public Option<MaskKey> Or { get; init; }

    public static MaskKey Lightness(Gamut working) => new(imaging_measure.light) { Axis = working.Luminance, Covering = true };

    public static MaskKey Luminance(Gamut working, LevelRange levels) => new(imaging_measure.light) { Axis = working.Luminance, Levels = Some(levels) };

    [Description("Pixels with a channel below the low level, or at the high one or above it")]
    public static MaskKey Clipping(LevelRange levels)
        => new(imaging_measure.least) {
            Levels = Some(levels with { High = float.PositiveInfinity }), Outside = true,
            Or = new MaskKey(imaging_measure.peak) { Levels = Some(new LevelRange(float.NegativeInfinity, float.BitDecrement(levels.High))), Outside = true },
        };

    [Description("Rises from 0 at the first level to 1 at the second, and falls where the second lies below")]
    public static MaskKey Rising(imaging_measure measure, float from, float to)
        => new(measure) {
            Levels = Some(from <= to ? new LevelRange((from + to) * 0.5f, float.PositiveInfinity) : new LevelRange(float.NegativeInfinity, (from + to) * 0.5f)),
            Softness = float.Abs(to - from) * 0.5f,
        };
}

public sealed record Mask(MaskOperation Operation, MaskKey Key, Option<Picture> Matte, bool Inverted);
