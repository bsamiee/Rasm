using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Deband(
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f), Usual(0d, 0.04d)] float Threshold = 2f / byte.MaxValue,
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 4f)] float Dither = 1f) : IEffect<Deband> {
    public static Deband Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    bool IEffect<Deband>.Idle => (float)Radius is 0f && Dither is 0f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some(context.Replacement(new Finishing.Debanding(
            input, (float)double.Min(Radius.Pixels(context.Canvas), int.Max(context.Extent.Width, context.Extent.Height)), Threshold, Dither) {
            Stored = context.Depth.Bind(static depth => depth.Levels).Map(static levels => 1f / levels.MaxCode).IfNone(1f / byte.MaxValue),
            Curve = context.Signal is Transfer.Linear ? context.Display.Encoding.Transfer : new Transfer.Linear(), Working = context.Working,
        }));
}

public sealed record Defringe([property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Amount = 1f) : IEffect<Defringe> {
    public static Defringe Default { get; } = new();
    public static Seq<EffectLook<Defringe>> Looks { get; } = [new("Purple", Default), new("Green", new Defringe { Hue = Angle.FromDegrees(120d) }), new("Every Hue", new Defringe { HueWidth = Angle.FromDegrees(180d) })];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    [Description("Stops across an edge that count as a full edge")]
    [Range(0.1f, 16f)] public float Contrast { get; init; } = 2f;
    public Angle Hue { get; init; } = Angle.FromDegrees(288d);
    [Description("Hues removed on each side")]
    public Angle HueWidth { get; init; } = Angle.FromDegrees(60d);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f || (float)Radius is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.FringeRemoval(
                (float)Radius.Pixels(context.Canvas), Contrast, Amount, (float)Hue.Revolutions, (float)HueWidth.Revolutions, context.Working)));
}

public closed record Dehaze : IEffect<Dehaze> {
    public sealed record Measured : Dehaze {
        [Description("How strongly the brightest, clearest air sets the color of the haze")]
        [Range(0f, 8f)] public float Selectivity { get; init; } = 1f;
        [Description("Share of the short side over which the air keeps its color")]
        [Range(0.01f, 1f)] public float Spread { get; init; } = 0.07f;
    }

    public sealed record Depth : Dehaze {
        [Description("Extinction coefficient per meter")]
        [Range(0f, float.MaxValue)] public float Density { get; init; } = 0.015f;
        public Unicolour Air { get; init; } = new(ColourSpace.RgbLinear, 1d);
        public ShortSideLength RefinementRadius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
        [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;
    }

    public static Dehaze Default { get; } = new Measured();
    public static Seq<EffectLook<Dehaze>> Looks { get; } = [new(nameof(Measured), Default), new(nameof(Depth), new Depth()), new("Mist", new Measured { Strength = -0.5f })];

    [Description("Share of the haze removed. Negative values add haze")]
    [Range(-1f, 1f)] public float Strength { get; init; } = 0.65f;
    [Range(float.Epsilon, 1f)] public float MinimumTransmission { get; init; } = 0.1f;
    [Description("Difference from the air's color below which a pixel is sky and keeps its light")]
    [Range(0f, 1f)] public float AirTolerance { get; init; } = 0.25f;

    public EffectNeeds Needs => this is Depth { Density: not 0f } && Strength is not 0f ? new EffectNeeds { Guides = [PlaneRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return this switch { { Strength: 0f } or Depth { Density: 0f } => Option<EffectResult>.None,
            Measured measured => Removed(new HazeRemoval(Strength) { Selectivity = measured.Selectivity, Spread = measured.Spread }),
            Depth depth =>
                from distances in context.Required(PlaneRole.Depth)
                let veil = context.Field(new ProceduralField.DepthVeil(distances, depth.Density))
                let radius = (int)double.Round(double.Min(int.Max(context.Extent.Width, context.Extent.Height), depth.RefinementRadius.Pixels(context.Canvas)), MidpointRounding.ToEven)
                from removed in Removed(new HazeRemoval(Strength, Some(context.Working.Linear(depth.Air).AsVector3())) {
                    Veil = Some(radius is 0 ? veil : new Picture.Filtered(veil, new ImageFilter.Guided(input, radius, depth.EdgeTolerance, context.Working) { Scalar = true })),
                })
                select removed,
        };

        Fin<Option<EffectResult>> Removed(HazeRemoval haze) => Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.LocalTone([], context.Working) {
            Haze = haze with { MinimumTransmission = MinimumTransmission, AirTolerance = AirTolerance },
        }));
    }
}

public sealed record DustRemoval(
    [property: Description("Stops a speck stands out before it counts")][property: Range(0f, 8f), Usual(0.1d, 2d)] float Threshold = 0.3f) : IEffect<DustRemoval> {
    public static DustRemoval Default { get; } = new();

    [Description("Half width of the largest speck or scratch")]
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));
    [Description("Times the texture around it a speck has to stand out")]
    [Range(0f, 64f)] public float Isolation { get; init; } = 6f;
    [Range(0f, 1f)] public float Dark { get; init; } = 1f;
    [Range(0f, 1f)] public float Bright { get; init; } = 1f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        double radius = double.Round(Radius.Pixels(context.Canvas), MidpointRounding.ToEven);
        return radius is 0d || this is { Dark: 0f, Bright: 0f } ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.DefectRepair(new DefectBounds.Small(radius), Threshold, context.Working) {
                Isolation = Isolation, Dark = Dark, Bright = Bright, Reach = (float)(5d * radius),
            }));
    }
}

public sealed record NoiseRemoval(
    [property: Description("Strength on light and dark, where 1 matches the measured noise")][property: Range(0f, 8f)] float Luminance = 1f,
    [property: Description("Strength on color, where 1 matches the measured noise")][property: Range(0f, 8f)] float Chroma = 2f) : IEffect<NoiseRemoval>, IDomains<NoiseRemoval> {
    public static NoiseRemoval Default { get; } = new();

    public static Seq<DomainRule<NoiseRemoval>> Domains { get; } = [
        .. Seq<Expression<Func<NoiseRemoval, float>>>(static state => state.Luminance, static state => state.Chroma)
            .Map(static strength => DomainRule.Of(strength, static _ => Scale.Free.Within(0d, 8d) with { Usual = Some((0d, 3d)) })),
    ];

    [Description("Halvings the noise is searched over. Coarse blotches need more")]
    [Range(1, 12)] public int Levels { get; init; } = 5;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this is { Luminance: 0f, Chroma: 0f } ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.NoiseReduction(Luminance, Chroma, Levels)));
}

public closed record Finishing : ProceduralField {
    public sealed record Debanding(Picture Picture, float Radius, float Threshold, float Dither) : Finishing {
        [Description("One step of the code the picture is stored in, as a share of its whole range")]
        public float Stored { get; init; } = 1f / byte.MaxValue;

        [Description("Curve from the light of the picture to that code, linear for a picture that holds codes already")]
        public Transfer Curve { get; init; } = new Transfer.Linear();
        public Gamut Working { get; init; } = Gamut.StandardRgb;
    }

    public sealed record Antialiasing(Picture Picture, Option<Picture> Protection, Vector3 Luminance, bool Encoded, float Threshold, int Search) : Finishing;
    public sealed record EncodeGain(Picture Standard, Picture Alternate, GainMap Map, Gamut Gamut) : Finishing;
    public sealed record DecodeGain(Picture Standard, Picture Gain, GainMap Map, float Weight) : Finishing;
}
