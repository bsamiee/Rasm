using System.Buffers.Binary;
using System.Numerics;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MaskOperation {
    public static readonly MaskOperation Add = new("add", 0f);
    public static readonly MaskOperation Subtract = new("subtract", 1f);
    public static readonly MaskOperation Multiply = new("multiply", 1f);

    public float Start { get; }
}

[SmartEnum<string>]
public sealed partial class BlendingMode {

    // --- [MODES]

    public static readonly BlendingMode Normal = new("normal", BinaryPrimitives.ReadUInt32BigEndian("norm"u8));
    public static readonly BlendingMode Multiply = new("multiply", BinaryPrimitives.ReadUInt32BigEndian("mul "u8));
    public static readonly BlendingMode Screen = new("screen", BinaryPrimitives.ReadUInt32BigEndian("scrn"u8));
    public static readonly BlendingMode Overlay = new("overlay", BinaryPrimitives.ReadUInt32BigEndian("over"u8));
    public static readonly BlendingMode Darken = new("darken", BinaryPrimitives.ReadUInt32BigEndian("dark"u8));
    public static readonly BlendingMode Lighten = new("lighten", BinaryPrimitives.ReadUInt32BigEndian("lite"u8));
    public static readonly BlendingMode ColorDodge = new("color-dodge", BinaryPrimitives.ReadUInt32BigEndian("div "u8));
    public static readonly BlendingMode ColorBurn = new("color-burn", BinaryPrimitives.ReadUInt32BigEndian("idiv"u8));
    public static readonly BlendingMode HardLight = new("hard-light", BinaryPrimitives.ReadUInt32BigEndian("hLit"u8));
    public static readonly BlendingMode SoftLight = new("soft-light", BinaryPrimitives.ReadUInt32BigEndian("sLit"u8));
    public static readonly BlendingMode Difference = new("difference", BinaryPrimitives.ReadUInt32BigEndian("diff"u8));
    public static readonly BlendingMode Exclusion = new("exclusion", BinaryPrimitives.ReadUInt32BigEndian("smud"u8));
    public static readonly BlendingMode Hue = new("hue", BinaryPrimitives.ReadUInt32BigEndian("hue "u8));
    public static readonly BlendingMode Saturation = new("saturation", BinaryPrimitives.ReadUInt32BigEndian("sat "u8));
    public static readonly BlendingMode Color = new("color", BinaryPrimitives.ReadUInt32BigEndian("colr"u8));
    public static readonly BlendingMode Luminosity = new("luminosity", BinaryPrimitives.ReadUInt32BigEndian("lum "u8));
    public static readonly BlendingMode Add = new("add", BinaryPrimitives.ReadUInt32BigEndian("lddg"u8));
    public static readonly BlendingMode Subtract = new("subtract", BinaryPrimitives.ReadUInt32BigEndian("fsub"u8));
    public static readonly BlendingMode Divide = new("divide", BinaryPrimitives.ReadUInt32BigEndian("fdiv"u8));
    public static readonly BlendingMode LinearLight = new("linear-light", BinaryPrimitives.ReadUInt32BigEndian("lLit"u8));

    public uint BlendModeKey { get; }

    // --- [BUILDERS]

    public PixelPass.Composited Composite(PixelPass backdrop, PixelPass layer, float opacity, Seq<Mask> masks, PixelAlphaCompositionMode alpha = PixelAlphaCompositionMode.SrcOver) =>
        new(backdrop, layer, new Compositing(this, opacity, masks, alpha));

    public Option<PixelPass> Mixed(PixelPass input, PixelPass stage, float mix, Seq<Mask> masks) =>
        mix is 0f ? None
        : this == Normal && mix is 1f && masks.IsEmpty ? stage
        : Composite(input, new PixelPass.Positional(stage, new PositionalOperation.Channels(stage, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.One)),
            mix, masks, PixelAlphaCompositionMode.SrcAtop);
}

public sealed record Mask(MaskOperation Operation, MaskKey Key, Option<PixelPass> Matte, bool Inverted);

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record MaskKey {
    public sealed record Alpha : MaskKey;
    public sealed record Lightness(Vector3 Luma) : MaskKey;
    public sealed record Luminance(Vector3 Luma, LevelRange Levels) : MaskKey;
    public sealed record Clipping(LevelRange Levels) : MaskKey;
}
