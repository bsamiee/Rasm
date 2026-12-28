using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Enhancement : ProceduralField {
    public sealed record Guided(PixelPass Picture, PixelPass Guide, int Radius, int Downsample, float Epsilon, Vector3 Luminance) : Enhancement;

    [Description("Share of the light that comes from the air in front of each surface")]
    public sealed record Veil(PixelPass Distances, float Density) : Enhancement;
}

public sealed record GuidedFilter : IEffect<GuidedFilter>, IDomains<GuidedFilter> {
    public static GuidedFilter Default { get; } = new();
    public static Seq<DomainRule<GuidedFilter>> Domains { get; } = [DomainRule.Of(static (GuidedFilter state) => state.Guide, static _ => EffectFiles.Picture)];

    [Description("Reference for edges. Uses this picture when empty.")]
    public Option<string> Guide { get; init; }

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    [Range(1, int.MaxValue)] public int Downsample { get; init; } = 4;
    [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;

    public EffectNeeds Needs => new() { Images = Guide.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Radius.Pixels(context.Extent) switch {
            < 0.5d => Option<EffectResult>.None,
            var pixels =>
                from valid in Fault.Unless(Downsample > 0 && EdgeTolerance is > 0f and <= 1f && EdgeTolerance * EdgeTolerance > 0f,
                    ImagingReason.Range, (Downsample, EdgeTolerance))
                from imported in Guide.Traverse(context.Image).As()
                let guide = imported.Map(frame => PixelPass.Of(frame, context.Encoding)).IfNone(input)
                let radius = int.CreateSaturating(double.Round(pixels, MidpointRounding.AwayFromZero))
                select Some(context.Picture(new Enhancement.Guided(input, guide, radius, Downsample, EdgeTolerance * EdgeTolerance, context.Working.Luminance))),
        };
}

public sealed record LocalTone : IEffect<LocalTone>, IDomains<LocalTone> {
    private const float SharpnessOctave = 0f;
    private const float TextureOctave = 1.5f;
    private const float ClarityOctave = 4.5f;
    private const float StructureOctave = 7.5f;

    public static LocalTone Default { get; } = new() { Clarity = 0.3f, Texture = 0.2f };

    public static Seq<EffectLook<LocalTone>> Looks { get; } = [
        new("Clarity", Default),
        new("Backlight", new LocalTone { Shadows = 1.6f, Highlights = -2f, Clarity = 0.4f, Texture = 0.3f }),
        new("Open Shadows", new LocalTone { Shadows = 1.5f }),
        new("Recover Highlights", new LocalTone { Highlights = -2.5f }),
        new("Soften", new LocalTone { Texture = -0.6f, Clarity = -0.2f }),
    ];

    public static Seq<DomainRule<LocalTone>> Domains { get; } = [
        .. Seq<Expression<Func<LocalTone, float>>>(static state => state.Shadows, static state => state.Highlights)
            .Map(static stops => DomainRule.Of(stops, static _ => Scale.Free.Within(-6d, 6d) with { Usual = Some((-3d, 3d)) })),
        .. Seq<Expression<Func<LocalTone, float>>>(
                static state => state.Sharpness, static state => state.Texture, static state => state.Clarity, static state => state.Structure)
            .Map(static gain => DomainRule.Of(gain, static _ => Scale.Free.Within(-1d, 8d) with { Usual = Some((-1d, 2d)) })),
    ];

    [Description("Stops added to the shadows. Contrast inside them stays")]
    public float Shadows { get; init; }
    [Description("Stops added to the highlights. Negative values bring back bright skies")]
    public float Highlights { get; init; }

    [Description("Gain on the finest detail")]
    public float Sharpness { get; init; }
    [Description("Gain on fine detail such as skin, bark and cloth")]
    public float Texture { get; init; }
    [Description("Gain on medium forms")]
    public float Clarity { get; init; }
    [Description("Gain on broad forms")]
    public float Structure { get; init; }

    [Description("Contrast in stops above which a change of light is an edge and stays as it is")]
    [Range(0.25f, 4f)] public float Edge { get; init; } = 1f;
    [Description("Contrast of grain at middle gray in stops, which gets no gain")]
    [Range(0f, 1f)] public float Noise { get; init; } = 0.02f;
    [Description("Stops from middle gray to half of the change in shadows or highlights")]
    [Range(0.25f, 8f)] public float Reach { get; init; } = 2f;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this is { Shadows: 0f, Highlights: 0f, Sharpness: 0f, Texture: 0f, Clarity: 0f, Structure: 0f }
            ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Filtered(input, new ImageFilter.LocalTone(Gains(context.Extent), context.Working) {
                Lift = new Vector2(Shadows, Highlights), Edge = Edge, Noise = Noise, Reach = Reach,
            }));

    private Seq<float> Gains(PixelExtent extent) {
        double finest = double.Log2((double)PixelExtent.Reference.ShortSide / extent.ShortSide);
        Seq<(float Octave, float Gain)> bands = [(SharpnessOctave, Sharpness), (TextureOctave, Texture), (ClarityOctave, Clarity), (StructureOctave, Structure)];
        return toSeq(Range(0, BitOperations.Log2((uint)extent.ShortSide))).Map(level => (float)(level + finest)).Map(octave =>
            bands.Zip(bands.Tail).Find(pair => octave < pair.Second.Octave)
                .Map(pair => float.Lerp(pair.First.Gain, pair.Second.Gain, float.Clamp((octave - pair.First.Octave) / (pair.Second.Octave - pair.First.Octave), 0f, 1f)))
                .IfNone(Structure)).Strict();
    }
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

    public EffectNeeds Needs => this is Depth { Density: not 0f } && Strength is not 0f ? new EffectNeeds { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        return this switch { { Strength: 0f } or Depth { Density: 0f } => Option<EffectResult>.None,
            Measured measured => Removed(new HazeRemoval(Strength) { Selectivity = measured.Selectivity, Spread = measured.Spread }),
            Depth depth =>
                from tolerance in Fault.Unless(depth.EdgeTolerance is > 0f and <= 1f && depth.EdgeTolerance * depth.EdgeTolerance > 0f, ImagingReason.Range, depth.EdgeTolerance)
                from distances in context.Required(GuideRole.Depth)
                let veil = (PixelPass)new PixelPass.Generated(context.Extent, new Enhancement.Veil(distances, depth.Density))
                let radius = (int)double.Round(double.Min(int.Max(context.Extent.Width, context.Extent.Height), depth.RefinementRadius.Pixels(context.Extent)), MidpointRounding.ToEven)
                from removed in Removed(new HazeRemoval(Strength, Some(context.Working.Linear(depth.Air).AsVector3())) {
                    Veil = Some(radius is 0 ? veil : new PixelPass.Filtered(veil, new ImageFilter.Guided(input.Straight, 2 * radius + 1, depth.EdgeTolerance * depth.EdgeTolerance))),
                })
                select removed,
        };

        Fin<Option<EffectResult>> Removed(HazeRemoval haze) => Some<EffectResult>(new PixelPass.Filtered(input, new ImageFilter.LocalTone([], context.Working) {
            Haze = haze with { MinimumTransmission = MinimumTransmission, AirTolerance = AirTolerance },
        }));
    }
}

public sealed record Equalize(
    [property: Description("Greatest gain in contrast")][property: Range(1f, 16f)] float Limit = 3f,
    [property: Range(0f, 1f)] float Amount = 0.5f) : IEffect<Equalize>, IDomains<Equalize> {
    public static Equalize Default { get; } = new();

    public static Seq<DomainRule<Equalize>> Domains { get; } = [
        DomainRule.Of(static (Equalize state) => state.Limit, static _ => Scale.Free.Within(1d, 16d) with { Usual = Some((1d, 6d)) }),
        DomainRule.Of(static (Equalize state) => state.Amount, static _ => Scale.Percent),
    ];

    [Description("Side of the tiles that share a histogram")]
    public ShortSideLength Tile { get; init; } = ShortSideLength.Create(1f / 6f);
    [Description("Stops around middle gray the histogram covers")]
    public LevelRange Stops { get; init; } = new(-9.5f, 4.5f);
    [Description("Moves areas and leaves their texture and noise as they are. Off, each pixel moves alone")]
    public bool KeepsDetail { get; init; } = true;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        int Tiles(int length) => int.Clamp((int)double.Round(length / double.Max(1d, Tile.Pixels(context.Extent)), MidpointRounding.ToEven), 1, 64);
        return Amount is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Filtered(input, new ImageFilter.LocalTone([], context.Working) {
                Equalization = new ToneEqualization(Tiles(context.Extent.Width), Tiles(context.Extent.Height), Stops, Limit, Amount), Base = KeepsDetail ? None : Some(0),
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

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this is { Luminance: 0f, Chroma: 0f } ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Filtered(input, new ImageFilter.NoiseReduction(Luminance, Chroma, Levels)));
}

public sealed record DustRemoval(
    [property: Description("Stops a speck stands out before it counts")][property: Range(0f, 8f)] float Threshold = 0.3f) : IEffect<DustRemoval>, IDomains<DustRemoval> {
    public static DustRemoval Default { get; } = new();

    public static Seq<DomainRule<DustRemoval>> Domains { get; } = [
        DomainRule.Of(static (DustRemoval state) => state.Threshold, static _ => Scale.Free.Within(0d, 8d) with { Usual = Some((0.1d, 2d)) }),
    ];

    [Description("Half width of the largest speck or scratch")]
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));
    [Description("Times the texture around it a speck has to stand out")]
    [Range(0f, 64f)] public float Isolation { get; init; } = 6f;
    [Range(0f, 1f)] public float Dark { get; init; } = 1f;
    [Range(0f, 1f)] public float Bright { get; init; } = 1f;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        double radius = double.Round(Radius.Pixels(context.Extent), MidpointRounding.ToEven);
        return radius is 0d || this is { Dark: 0f, Bright: 0f } ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Filtered(input, new ImageFilter.DefectRepair(new DefectBounds.Small(radius), Threshold, context.Working) {
                Isolation = Isolation, Dark = Dark, Bright = Bright, Reach = (float)(5d * radius),
            }));
    }
}

public sealed record Defringe([property: Range(0f, 1f)] float Amount = 1f) : IEffect<Defringe>, IDomains<Defringe> {
    public static Defringe Default { get; } = new();
    public static Seq<EffectLook<Defringe>> Looks { get; } = [new("Purple", Default), new("Green", new Defringe { Hue = Angle.FromDegrees(120d) }), new("Every Hue", new Defringe { HueWidth = Angle.FromDegrees(180d) })];
    public static Seq<DomainRule<Defringe>> Domains { get; } = [DomainRule.Of(static (Defringe state) => state.Amount, static _ => Scale.Percent)];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    [Description("Stops across an edge that count as a full edge")]
    [Range(0.1f, 16f)] public float Contrast { get; init; } = 2f;
    public Angle Hue { get; init; } = Angle.FromDegrees(288d);
    [Description("Hues removed on each side")]
    public Angle HueWidth { get; init; } = Angle.FromDegrees(60d);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Amount is 0f || (float)Radius is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Filtered(input, new ImageFilter.FringeRemoval(
                (float)Radius.Pixels(context.Extent), Contrast, Amount, (float)Hue.Revolutions, (float)HueWidth.Revolutions, context.Working)));
}
