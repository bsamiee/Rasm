using System.ComponentModel;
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

[SmartEnum]
public sealed partial class MaskMeasure {
    [Description("Alpha")] public static readonly MaskMeasure Coverage = new();
    [Description("Red channel as stored, as a matte or a drawn stroke holds it")] public static readonly MaskMeasure Value = new();
    [Description("Luminance as stored")] public static readonly MaskMeasure Level = new();
    [Description("Luminance times coverage")] public static readonly MaskMeasure CoveringLevel = new();
    [Description("Luminance in stops")] public static readonly MaskMeasure Light = new();
    [Description("Root mean square of the channels in stops")] public static readonly MaskMeasure MeanLight = new();
    [Description("Brightest channel in stops")] public static readonly MaskMeasure PeakLight = new();
    [Description("Every channel at once, the least against the low level and the greatest against the high one")] public static readonly MaskMeasure Channels = new();
    [Description("Turns around the hexagon of red, green and blue, 0 at magenta and 1/6 at red")] public static readonly MaskMeasure Hue = new();
    [Description("Distance of the least channel below the greatest, as a share of the greatest")] public static readonly MaskMeasure Saturation = new();
    [Description("Distance of the three channels from luminance, summed")] public static readonly MaskMeasure Colorfulness = new();
    [Description("That distance against the light it lies in")] public static readonly MaskMeasure RelativeColorfulness = new();
    [Description("Oklab hue in turns")] public static readonly MaskMeasure PerceivedHue = new();
    [Description("Oklab chroma")] public static readonly MaskMeasure PerceivedChroma = new();
    [Description("Oklab lightness")] public static readonly MaskMeasure PerceivedLightness = new();
    [Description("Red channel as a distance, which the background does not have")] public static readonly MaskMeasure Distance = new();
    [Description("Place of a stored position along the axis")] public static readonly MaskMeasure Height = new();
    [Description("Cosine between a stored normal and the axis")] public static readonly MaskMeasure Facing = new();
}

[Description("What a mask measures in its picture, and how much of it that covers")]
public sealed record MaskKey(MaskMeasure Measure) {
    public static MaskKey Alpha { get; } = new(MaskMeasure.Coverage);

    [Description("Share of each channel in luminance, or the direction a height or a normal is measured along")]
    public Vector3 Axis { get; init; } = Gamut.StandardRgb.Luminance;
    [Description("Values that are covered, in the unit of the measure. None takes the value itself as coverage")]
    public Option<LevelRange> Levels { get; init; }
    [Description("Covers what lies beyond the levels")]
    public bool Outside { get; init; }
    [Description("Half the width of the edge at each level, in the unit of the measure")]
    public float Softness { get; init; }

    public static MaskKey Lightness(Gamut working) => new(MaskMeasure.CoveringLevel) { Axis = working.Luminance };

    public static MaskKey Luminance(Gamut working, LevelRange levels) => new(MaskMeasure.Level) { Axis = working.Luminance, Levels = Some(levels) };

    [Description("Pixels with a channel below the low level, or at the high one or above it")]
    public static MaskKey Clipping(LevelRange levels) => new(MaskMeasure.Channels) { Levels = Some(levels with { High = float.BitDecrement(levels.High) }), Outside = true };
}

public sealed record Mask(MaskOperation Operation, MaskKey Key, Option<Picture> Matte, bool Inverted);
