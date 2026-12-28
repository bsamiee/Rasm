using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this is { Shadows: 0f, Highlights: 0f, Sharpness: 0f, Texture: 0f, Clarity: 0f, Structure: 0f }
            ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.LocalTone(Gains(context.Extent), context.Working) {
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
