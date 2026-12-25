using System.Buffers.Binary;
using System.ComponentModel;
using Rasm.Imaging.Color;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AlphaComposition { SrcOver, Src, SrcAtop, SrcIn, SrcOut, Dest, DestAtop, DestOver, DestIn, DestOut, Clear, Xor, Plus, Light }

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

public sealed record Mask(MaskOperation Operation, MaskKey Key, Option<PixelPass> Matte, bool Inverted);

public closed record BlendingSpace(Gamut Working) {
    public sealed record SceneLinear(Gamut Working) : BlendingSpace(Working) {
        [Description("Share of the reference white a source reflects when it leaves the backdrop unchanged")] public float Grey { get; init; } = Metering.MiddleGray;
    }

    public sealed record Logarithmic(Gamut Working) : BlendingSpace(Working) {
        [Description("Share of the reference white at half the signal")] public float Grey { get; init; } = Metering.MiddleGray;
        [Description("Stops from grey to the full signal")] public float Latitude { get; init; } = 10f;
    }

    public sealed record Display(Gamut Working) : BlendingSpace(Working);

    public sealed record Signal(Gamut Working) : BlendingSpace(Working);

    public static BlendingSpace Scene { get; } = new SceneLinear(Gamut.StandardRgb);
    public static BlendingSpace Stored { get; } = new Signal(Gamut.StandardRgb);

    [Description("Pixel value of the reference white, 1 for relative light and 203 for candelas per square meter")] public float White { get; init; } = 1f;
}

[SmartEnum<string>]
public sealed partial class BlendingMode {
    public static readonly BlendingMode Normal = new("normal", "norm"u8);
    public static readonly BlendingMode Multiply = new("multiply", "mul "u8);
    public static readonly BlendingMode Screen = new("screen", "scrn"u8);
    public static readonly BlendingMode Overlay = new("overlay", "over"u8);
    public static readonly BlendingMode Darken = new("darken", "dark"u8);
    public static readonly BlendingMode Lighten = new("lighten", "lite"u8);
    public static readonly BlendingMode ColorDodge = new("color-dodge", "div "u8);
    public static readonly BlendingMode ColorBurn = new("color-burn", "idiv"u8);
    public static readonly BlendingMode HardLight = new("hard-light", "hLit"u8);
    public static readonly BlendingMode SoftLight = new("soft-light", "sLit"u8);
    public static readonly BlendingMode Difference = new("difference", "diff"u8);
    public static readonly BlendingMode Exclusion = new("exclusion", "smud"u8);
    public static readonly BlendingMode Hue = new("hue", "hue "u8);
    public static readonly BlendingMode Saturation = new("saturation", "sat "u8);
    public static readonly BlendingMode Color = new("color", "colr"u8);
    public static readonly BlendingMode Luminosity = new("luminosity", "lum "u8);
    public static readonly BlendingMode Add = new("add", "lddg"u8);
    public static readonly BlendingMode Subtract = new("subtract", "fsub"u8);
    public static readonly BlendingMode Divide = new("divide", "fdiv"u8);
    public static readonly BlendingMode LinearLight = new("linear-light", "lLit"u8);
    public static readonly BlendingMode Dissolve = new("dissolve", "diss"u8);
    public static readonly BlendingMode LinearBurn = new("linear-burn", "lbrn"u8);
    public static readonly BlendingMode DarkerColor = new("darker-color", "dkCl"u8);
    public static readonly BlendingMode LighterColor = new("lighter-color", "lgCl"u8);
    public static readonly BlendingMode VividLight = new("vivid-light", "vLit"u8);
    public static readonly BlendingMode PinLight = new("pin-light", "pLit"u8);
    public static readonly BlendingMode HardMix = new("hard-mix", "hMix"u8);

    internal uint BlendModeKey { get; }

    private BlendingMode(string key, ReadOnlySpan<byte> blendModeKey) : this(key, BinaryPrimitives.ReadUInt32BigEndian(blendModeKey)) { }

    public PixelPass.Composited Composite(
        PixelPass backdrop, PixelPass layer, float opacity, Seq<Mask> masks, AlphaComposition alpha = AlphaComposition.SrcOver, Option<BlendingSpace> space = default,
        Option<PixelPass> transmission = default, uint seed = 0u)
        => new(backdrop, layer, this, opacity, masks, alpha, space.IfNone(BlendingSpace.Scene)) { Transmission = transmission, Seed = seed };

    public PixelPass Layered(PixelPass input, PixelPass layer, float opacity, Seq<Mask> masks, Option<BlendingSpace> space = default)
        => opacity is 0f ? input : Composite(input, layer, opacity, masks, this == Add ? AlphaComposition.Light : AlphaComposition.SrcOver, space);

    public Option<PixelPass> Mixed(PixelPass input, PixelPass stage, float mix, Seq<Mask> masks, Option<BlendingSpace> space = default) {
        Seq<Mask> keyed = masks.Map(mask => mask.Matte.IsSome ? mask : mask with { Matte = Some(input) }).Strict();
        return (mix, this == Normal, masks.IsEmpty) switch {
            (0f, _, _) => None,
            (1f, true, true) => stage,
            (_, true, _) => Composite(Composite(input, input.Opaque, mix, keyed, AlphaComposition.DestOut), stage, mix, keyed, AlphaComposition.Plus),
            _ => input.Recolored(Composite(input.Straight, stage.Straight, mix, keyed, space: space)),
        };
    }
}
