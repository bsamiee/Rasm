using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet.Units;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ToneEqualization(
    uint Columns, uint Rows,
    LevelRange Range,
    float Limit,
    float Amount);

public sealed record LocalTone : IEffect<LocalTone>, IDomains<LocalTone> {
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

    public float Shadows { get; init; }
    public float Highlights { get; init; }

    public float Sharpness { get; init; }
    public float Texture { get; init; }
    public float Clarity { get; init; }
    public float Structure { get; init; }

    [Range(0.25f, 4f)] public float Edge { get; init; } = 1f;
    [Range(0f, 1f)] public float Noise { get; init; } = 0.02f;
    [Range(0.25f, 8f)] public float Reach { get; init; } = 2f;

    Option<EffectReach> IEffect<LocalTone>.Reach(EffectContext context) => context.Reach(Toning(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this is { Shadows: 0f, Highlights: 0f, Sharpness: 0f, Texture: 0f, Clarity: 0f, Structure: 0f }
            ? Option<EffectResult>.None
            : Toning(context).In(input, context).Map(toning => Some<EffectResult>(new Picture.Filtered(input, toning)));

    private LocalToneFilter Toning(EffectContext context) {
        Seq<(float Width, float Gain)> gains = Seq<(double Octave, float Gain)>((0d, Sharpness), (1.5d, Texture), (4.5d, Clarity), (7.5d, Structure))
            .Map(static band => (Width: PixelExtent.Reference.Share(double.Exp2(band.Octave)), band.Gain)).Strict();
        return new(gains, context.Working) { Lift = new Vector2(Shadows, Highlights), Edge = Edge, Noise = Noise, Reach = Reach };
    }
}

public sealed record LocalToneFilter(
    Seq<(float Width, float Gain)> Gains, Gamut Working) : ImageFilter {
    public LevelRange Range { get; init; } = new(-9f, 6f);
    public Vector2 Contrast { get; init; } = Vector2.One;
    public Vector2 Lift { get; init; }
    public Vector2 Detail { get; init; } = Vector2.One;
    public float Reach { get; init; } = 2f;
    public float Edge { get; init; } = 1f;
    public float Noise { get; init; } = 0.02f;
    public float Pivot { get; init; } = Metering.MiddleGray;
    public float Area { get; init; } = 1f / 8f;
    public Option<ToneEqualization> Equalization { get; init; }
    public Option<HazeRemoval> Haze { get; init; }
    public Option<(PixelExtent Extent, Point Origin, Picture Overview, PixelExtent Size)> Whole { get; init; }

    public bool SurveysWholePicture => Equalization.IsSome || Haze.Exists(static haze => haze.Air.IsNone);

    internal Fin<LocalToneFilter> In(Picture input, EffectContext context)
        => context.Window.Match(
            Some: held => SurveysWholePicture ? context.Entire(input).Map(whole => this with { Whole = Some((held.Extent, held.Origin, whole.Input, whole.Context.Extent)) })
                : this with { Whole = Some((held.Extent, held.Origin, input, context.Extent)) },
            None: () => this);
}

public sealed record HazeRemoval(float Strength, Option<Vector3> Air = default) {
    public float MinimumTransmission { get; init; } = 0.1f;
    public float AirTolerance { get; init; } = 0.25f;
    public Option<Picture> Veil { get; init; }
    public Option<float> VeilWidth { get; init; }
    public float VeilPower { get; init; } = 4f;
    public float Spread { get; init; } = 0.07f;
    public float Selectivity { get; init; } = 1f;
    public float Smoothness { get; init; } = 0.1f;
    public float Clipping { get; init; } = float.PositiveInfinity;
}

public sealed record Equalize(
    [property: Range(1f, 16f)][property: Usual(1d, 6d)] float Limit = 3f,
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float Amount = 0.5f) : IEffect<Equalize> {
    public static Equalize Default { get; } = new();

    public ShortSideLength Tile { get; init; } = ShortSideLength.Create(1f / 6f);
    public LevelRange Stops { get; init; } = new(-9.5f, 4.5f);
    public bool KeepsDetail { get; init; } = true;

    public Option<EffectReach> Reach(EffectContext context) => context.Reach(Evening(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f ? Option<EffectResult>.None : Evening(context).In(input, context).Map(evening => Some<EffectResult>(new Picture.Filtered(input, evening)));

    private LocalToneFilter Evening(EffectContext context) {
        LocalToneFilter areas = new([], context.Working) { Equalization = new ToneEqualization(Tiles(context.Canvas.Width), Tiles(context.Canvas.Height), Stops, Limit, Amount) };
        return KeepsDetail ? areas : areas with { Area = 0f };

        uint Tiles(int length) => (uint)double.Clamp(double.Round(length / double.Max(1d, Tile.Pixels(context.Canvas)), MidpointRounding.ToEven), 1d, 64d);
    }
}
