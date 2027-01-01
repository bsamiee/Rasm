using System.Buffers.Binary;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Shading;
using ShimSkiaSharp;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AlphaComposition { SrcOver, Src, SrcAtop, SrcIn, SrcOut, Dest, DestAtop, DestOver, DestIn, DestOut, Clear, Xor, Plus, Light }

public closed record BlendingSpace(Gamut Working) {
    public sealed record SceneLinear(Gamut Working) : BlendingSpace(Working) {
        public float Grey { get; init; } = Metering.MiddleGray;
    }

    public sealed record Logarithmic(Gamut Working) : BlendingSpace(Working) {
        public float Grey { get; init; } = Metering.MiddleGray;
        public float Latitude { get; init; } = 10f;
    }

    public sealed record Display(Gamut Working) : BlendingSpace(Working);

    public sealed record Signal(Gamut Working) : BlendingSpace(Working);

    public static BlendingSpace Scene { get; } = new SceneLinear(Gamut.StandardRgb);
    public static BlendingSpace Stored { get; } = new Signal(Gamut.StandardRgb);

    public float White { get; init; } = 1f;
}

[SmartEnum<string>]
public sealed partial class BlendingMode {
    public static readonly BlendingMode Normal = new(Preset.Key(), "norm"u8, shading_blend_mode.normal, SKBlendMode.SrcOver);
    public static readonly BlendingMode Multiply = new(Preset.Key(), "mul "u8, shading_blend_mode.multiply, SKBlendMode.Multiply);
    public static readonly BlendingMode Screen = new(Preset.Key(), "scrn"u8, shading_blend_mode.screen, SKBlendMode.Screen);
    public static readonly BlendingMode Overlay = new(Preset.Key(), "over"u8, shading_blend_mode.overlay, SKBlendMode.Overlay);
    public static readonly BlendingMode Darken = new(Preset.Key(), "dark"u8, shading_blend_mode.darken, SKBlendMode.Darken);
    public static readonly BlendingMode Lighten = new(Preset.Key(), "lite"u8, shading_blend_mode.lighten, SKBlendMode.Lighten);
    public static readonly BlendingMode ColorDodge = new(Preset.Key(), "div "u8, shading_blend_mode.color_dodge, SKBlendMode.ColorDodge);
    public static readonly BlendingMode ColorBurn = new(Preset.Key(), "idiv"u8, shading_blend_mode.color_burn, SKBlendMode.ColorBurn);
    public static readonly BlendingMode HardLight = new(Preset.Key(), "hLit"u8, shading_blend_mode.hard_light, SKBlendMode.HardLight);
    public static readonly BlendingMode SoftLight = new(Preset.Key(), "sLit"u8, shading_blend_mode.soft_light, SKBlendMode.SoftLight);
    public static readonly BlendingMode Difference = new(Preset.Key(), "diff"u8, shading_blend_mode.difference, SKBlendMode.Difference);
    public static readonly BlendingMode Exclusion = new(Preset.Key(), "smud"u8, shading_blend_mode.exclusion, SKBlendMode.Exclusion);
    public static readonly BlendingMode Hue = new(Preset.Key(), "hue "u8, shading_blend_mode.hue, SKBlendMode.Hue);
    public static readonly BlendingMode Saturation = new(Preset.Key(), "sat "u8, shading_blend_mode.saturation, SKBlendMode.Saturation);
    public static readonly BlendingMode Color = new(Preset.Key(), "colr"u8, shading_blend_mode.color, SKBlendMode.Color);
    public static readonly BlendingMode Luminosity = new(Preset.Key(), "lum "u8, shading_blend_mode.luminosity, SKBlendMode.Luminosity);
    public static readonly BlendingMode Add = new(Preset.Key(), "lddg"u8, shading_blend_mode.add, SKBlendMode.Plus);
    public static readonly BlendingMode Subtract = new(Preset.Key(), "fsub"u8, shading_blend_mode.subtract);
    public static readonly BlendingMode Divide = new(Preset.Key(), "fdiv"u8, shading_blend_mode.divide);
    public static readonly BlendingMode LinearLight = new(Preset.Key(), "lLit"u8, shading_blend_mode.linear_light);
    public static readonly BlendingMode Dissolve = new(Preset.Key(), "diss"u8, shading_blend_mode.dissolve);
    public static readonly BlendingMode LinearBurn = new(Preset.Key(), "lbrn"u8, shading_blend_mode.linear_burn);
    public static readonly BlendingMode DarkerColor = new(Preset.Key(), "dkCl"u8, shading_blend_mode.darker_color);
    public static readonly BlendingMode LighterColor = new(Preset.Key(), "lgCl"u8, shading_blend_mode.lighter_color);
    public static readonly BlendingMode VividLight = new(Preset.Key(), "vLit"u8, shading_blend_mode.vivid_light);
    public static readonly BlendingMode PinLight = new(Preset.Key(), "pLit"u8, shading_blend_mode.pin_light);
    public static readonly BlendingMode HardMix = new(Preset.Key(), "hMix"u8, shading_blend_mode.hard_mix);

    internal uint BlendModeKey { get; }
    public shading_blend_mode Mode { get; }
    internal Option<SKBlendMode> Svg { get; }

    private BlendingMode(string key, ReadOnlySpan<byte> blendModeKey, shading_blend_mode mode, Option<SKBlendMode> svg = default) : this(key, BinaryPrimitives.ReadUInt32BigEndian(blendModeKey), mode, svg) { }

    public Picture.Composited Composite(
        Picture backdrop, Picture layer, float opacity, Seq<Mask> masks, AlphaComposition alpha = AlphaComposition.SrcOver, Option<BlendingSpace> space = default,
        Option<Picture> transmission = default, uint seed = 0u)
        => new(backdrop, layer, this, opacity, masks, alpha, space.IfNone(BlendingSpace.Scene)) { Transmission = transmission, Seed = seed };

    public Picture Layered(Picture input, Picture layer, float opacity, Seq<Mask> masks, Option<BlendingSpace> space = default, bool addsLight = false)
        => opacity is 0f ? input : Composite(input, layer, opacity, masks, addsLight || this == Add ? AlphaComposition.Light : AlphaComposition.SrcOver, space);

    public Option<Picture> Mixed(Picture input, Picture stage, float mix, Seq<Mask> masks, Option<BlendingSpace> space = default) {
        Seq<Mask> keyed = masks.Map(mask => mask.Matte.IsSome ? mask : mask with { Matte = Some(input) }).Strict();
        return (mix, this == Normal, masks.IsEmpty) switch {
            (0f, _, _) => None,
            (1f, true, true) => stage,
            (_, true, _) => Composite(Composite(input, input.Opaque, mix, keyed, AlphaComposition.DestOut), stage, mix, keyed, AlphaComposition.Plus),
            _ => input.Recolored(Composite(input.Straight, stage.Straight, mix, keyed, space: space)),
        };
    }
}
