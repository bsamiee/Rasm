using System.Buffers.Binary;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AlphaComposition {
    SrcOver = 0,
    Src = 1,
    SrcAtop = 2,
    SrcIn = 3,
    SrcOut = 4,
    Dest = 5,
    DestAtop = 6,
    DestOver = 7,
    DestIn = 8,
    DestOut = 9,
    Clear = 10,
    Xor = 11,
    Plus = 12,
}

// --- [MODELS] --------------------------------------------------------------------------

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

[SmartEnum<string>]
public sealed partial class BlendingMode {

    // --- [MODES]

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

    private BlendingMode(string key, ReadOnlySpan<byte> blendModeKey) : this(key, BinaryPrimitives.ReadUInt32BigEndian(blendModeKey)) { }

    internal uint BlendModeKey { get; }

    // --- [BUILDERS]

    public PixelPass.Composited Composite(PixelPass backdrop, PixelPass layer, float opacity, Seq<Mask> masks, AlphaComposition alpha = AlphaComposition.SrcOver)
        => new(backdrop, layer, this, opacity, masks, alpha);

    public PixelPass Layered(PixelPass input, PixelPass layer, float opacity, Seq<Mask> masks)
        => (opacity, this == Normal) switch {
            (0f, _) => input,
            (_, true) => Composite(input, layer, opacity, masks),
            _ => Mixed(input, layer, opacity, masks.Add(new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(layer), Inverted: false))).IfNone(input),
        };

    public PixelPass Radiated(PixelPass input, PixelPass layer, float opacity, Seq<Mask> masks) {
        Seq<Mask> keyed = opacity is not 0f && this == Normal ? Keyed(input, masks) : masks;
        return (opacity, this == Normal, this == Add) switch {
            (0f, _, _) => input,
            (_, true, _) => Composite(Composite(input, layer, opacity, keyed, AlphaComposition.DestOut), layer, opacity, keyed, AlphaComposition.Plus),
            (_, _, true) => Composite(input, layer.Opaque, opacity, masks, AlphaComposition.Plus).WithAlpha(input),
            _ => Layered(input, layer, opacity, masks),
        };
    }

    public Option<PixelPass> Mixed(PixelPass input, PixelPass stage, float mix, Seq<Mask> masks)
        => (mix, this == Normal, masks.IsEmpty) switch {
            (0f, _, _) => None,
            (1f, true, true) => stage,
            var (_, normal, _) => Keyed(input, masks) switch {
                var keyed when normal => Composite(Composite(input, input.Opaque, mix, keyed, AlphaComposition.DestOut), stage, mix, keyed, AlphaComposition.Plus),
                var keyed => input.Recolored(Composite(input.Straight, stage.Straight, mix, keyed)),
            },
        };

    private static Seq<Mask> Keyed(PixelPass input, Seq<Mask> masks) => masks.Map(mask => mask.Matte.IsSome ? mask : mask with { Matte = Some(input) }).Strict();
}
