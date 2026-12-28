using System.ComponentModel;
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
    int Columns, int Rows,
    [property: Description("Stops around middle gray the histogram covers")] LevelRange Range,
    [property: Description("Greatest gain in contrast")] float Limit,
    [property: Description("Share of the equalized level taken")] float Amount);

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

    Option<EffectReach> IEffect<LocalTone>.Reach(EffectContext context) => context.Reads.Bind(reads => reads(Toning(context)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this is { Shadows: 0f, Highlights: 0f, Sharpness: 0f, Texture: 0f, Clarity: 0f, Structure: 0f }
            ? Option<EffectResult>.None
            : Toning(context).In(input, context).Map(toning => Some<EffectResult>(new Picture.Filtered(input, toning)));

    private LocalToneFilter Toning(EffectContext context) => new(Gains(), context.Working) { Lift = new Vector2(Shadows, Highlights), Edge = Edge, Noise = Noise, Reach = Reach };

    private Seq<(float Width, float Gain)> Gains()
        => Seq<(double Octave, float Gain)>((0d, Sharpness), (1.5d, Texture), (4.5d, Clarity), (7.5d, Structure))
            .Map(static band => (Width: PixelExtent.Reference.Share(double.Exp2(band.Octave)), band.Gain)).Strict();
}

public sealed record LocalToneFilter(
    [property: Description("Gains on detail by its width as a share of the short side, narrowest first. A width between two takes a gain between theirs, one past the ends the nearest")]
    Seq<(float Width, float Gain)> Gains, Gamut Working) : ImageFilter {
    public LevelRange Range { get; init; } = new(-9f, 6f);
    public Vector2 Contrast { get; init; } = Vector2.One;
    public Vector2 Lift { get; init; }
    public Vector2 Detail { get; init; } = Vector2.One;
    public float Reach { get; init; } = 2f;
    public float Edge { get; init; } = 1f;
    public float Noise { get; init; } = 0.02f;
    public float Pivot { get; init; } = Metering.MiddleGray;
    [Description("Width of the area that shares one tone, as a share of the short side, 0 for each pixel alone")]
    public float Area { get; init; } = 1f / 8f;
    public Option<ToneEqualization> Equalization { get; init; }
    public Option<HazeRemoval> Haze { get; init; }
    [Description("The picture this one is a part of: its size and the first pixel of the part in it, with a copy of it at any size, which tells how its tiles are equalized and what light its air has")]
    public Option<(PixelExtent Extent, Point Origin, Picture Overview, PixelExtent Size)> Whole { get; init; }

    [Description("Whether equalization or estimation of atmospheric light requires reading the whole picture before drawing a region")]
    public bool SurveysWholePicture => Equalization.IsSome || Haze.Exists(static haze => haze.Air.IsNone);

    [Description("The same tone where an effect draws a part of a picture")]
    internal Fin<LocalToneFilter> In(Picture input, EffectContext context)
        => context.Window.Match(
            Some: held => SurveysWholePicture ? context.Entire(input).Map(whole => this with { Whole = Some((held.Extent, held.Origin, whole.Input, whole.Context.Extent)) })
                : this with { Whole = Some((held.Extent, held.Origin, input, context.Extent)) },
            None: () => Fin.Succ(this));
}

public sealed record HazeRemoval(float Strength, Option<Vector3> Air = default) {
    public float MinimumTransmission { get; init; } = 0.1f;
    public float AirTolerance { get; init; } = 0.25f;
    [Description("Share of the light that comes from the air, where the picture alone does not have to tell")]
    public Option<Picture> Veil { get; init; }
    [Description("Width over which like light shares one haze, as a share of the short side, 0 to take a veil as it is. A given veil is taken as it is when empty")]
    public Option<float> VeilWidth { get; init; }
    public float VeilPower { get; init; } = 4f;
    public float Spread { get; init; } = 0.07f;
    public float Selectivity { get; init; } = 1f;
    public float Smoothness { get; init; } = 0.1f;
    public float Clipping { get; init; } = float.PositiveInfinity;
}

public sealed record Equalize(
    [property: Description("Greatest gain in contrast")][property: Range(1f, 16f), Usual(1d, 6d)] float Limit = 3f,
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Amount = 0.5f) : IEffect<Equalize> {
    public static Equalize Default { get; } = new();

    [Description("Side of the tiles that share a histogram")]
    public ShortSideLength Tile { get; init; } = ShortSideLength.Create(1f / 6f);
    [Description("Stops around middle gray the histogram covers")]
    public LevelRange Stops { get; init; } = new(-9.5f, 4.5f);
    [Description("Moves areas and leaves their texture and noise as they are. Off, each pixel moves alone")]
    public bool KeepsDetail { get; init; } = true;

    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Bind(reads => reads(Evening(context)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f ? Option<EffectResult>.None : Evening(context).In(input, context).Map(evening => Some<EffectResult>(new Picture.Filtered(input, evening)));

    private LocalToneFilter Evening(EffectContext context) {
        LocalToneFilter areas = new([], context.Working) { Equalization = new ToneEqualization(Tiles(context.Canvas.Width), Tiles(context.Canvas.Height), Stops, Limit, Amount) };
        return KeepsDetail ? areas : areas with { Area = 0f };

        int Tiles(int length) => int.Clamp((int)double.Round(length / double.Max(1d, Tile.Pixels(context.Canvas)), MidpointRounding.ToEven), 1, 64);
    }
}
