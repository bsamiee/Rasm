using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Painting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CanvasWeave(
    Angle Rotation = default,
    [property: Description("Spacing of weft yarns relative to warp yarns")] float PitchRatio = 1f,
    [property: Range(0d, 1d)] float RaisedYarn = 0.35f,
    [property: Range(0d, 1d)] float RecessedYarn = 0.1225f,
    [property: Description("Variation in the thickness of a yarn")][property: Range(0d, 1d)] float Slub = 0.25f,
    [property: Description("Fine surface irregularity between yarns")][property: Range(0d, 1d)] float Tooth = 0.18f,
    int Seed = 0) {
    internal bool IsValid(float pitch)
        => float.IsFinite((float)Rotation.Radians) && pitch * PitchRatio is > 0f and < float.PositiveInfinity
            && RaisedYarn is >= 0f and <= 1f && RecessedYarn is >= 0f and <= 1f && Slub is >= 0f and <= 1f && Tooth is >= 0f and <= 1f;
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class KuwaharaFinish {
    public float Hold { get; }
    public LevelRange Band { get; }
    public float Relief { get; }
    public float Pitch { get; }
    public CanvasWeave Weave { get; }

    [MethodShape]
    public static Fin<KuwaharaFinish> Validated(float hold, LevelRange band, float relief, float pitch, CanvasWeave weave)
        => Fault.Unless(
                hold is >= 0f and <= 1f && band.Low >= 0f && band.High >= band.Low && float.IsFinite(band.High)
                    && relief is >= 0f and < float.PositiveInfinity && pitch is >= 0f and < float.PositiveInfinity
                    && (relief is 0f || (pitch > 0f && weave.IsValid(pitch))),
                ImagingReason.Range, (hold, band, relief, pitch, weave))
            .Map(_ => new KuwaharaFinish(hold, band, relief, pitch, weave));
}

public sealed record Painterly : IEffect<Painterly>, IDomains<Painterly> {
    public static Seq<DomainRule<Painterly>> Domains { get; } = [
        DomainRule.Of(static (Painterly state) => state.Size.Value, static _ => Scale.Free with { Usual = Some((0.004d, 0.035d)) }),
    ];

    public Varying<ShortSideLength> Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(14d));

    [Description("Share of the original edge kept between strokes")]
    [Range(0d, 1d)]
    public float StrokeHold { get; init; }

    [Description("Edge strength over which stroke hold rises")]
    public LevelRange EdgeBand { get; init; } = new(0.015f, 0.15f);

    [Description("Canvas relief in stops of reflected light")]
    [Range(0d, 1d)]
    public float CanvasRelief { get; init; }

    [Description("Power by which the calmest side of the brush outweighs the others")]
    [Range(0d, 64d)]
    public float Sharpness { get; init; } = 8f;

    [Description("Stretch of the brush along the form, 0 for a round one")]
    [Range(-0.9d, 4d)]
    public float Eccentricity { get; init; } = 1f;

    [Description("Length over which the form is averaged")]
    public ShortSideLength Uniformity { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

    [Description("Relief of brush strokes drawn along the flow of the picture, in stops of reflected light")]
    [Range(0d, 4d)]
    public float Impasto { get; init; } = 0.5f;

    public ShortSideLength CanvasPitch { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(8d));

    public CanvasWeave Weave { get; init; } = new();

    public static Painterly Default { get; } = new();

    public static Seq<EffectLook<Painterly>> Looks { get; } = [
        new("Anisotropic", Default),
        new("Classic", Default with { Sharpness = 16f, Eccentricity = 0f, Uniformity = ShortSideLength.Create(0f), Impasto = 0f }),
        new("Canvas", Default with { StrokeHold = 0.25f, CanvasRelief = 0.12f }),
    ];

    public EffectNeeds Needs => Size.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from radius in context.Varied(input, Size)
           from finish in this is { StrokeHold: 0f, CanvasRelief: 0f }
               ? Option<KuwaharaFinish>.None
               : KuwaharaFinish.Validated(StrokeHold, EdgeBand, CanvasRelief, (float)CanvasPitch.Pixels(context.Canvas), Weave).Map(Some)
           let sectors = new ImageFilter.KuwaharaSectors(radius, Uniformity.Pixels(context.Canvas) / 3d, Sharpness, Eccentricity, Impasto, finish)
           from valid in Fault.Unless(float.IsFinite(Sharpness) && Impasto is >= 0f and <= 4f, ImagingReason.Range, (Sharpness, Impasto))
           from taps in sectors.Taps
           select taps is 1 && Impasto is 0f && finish.ForAll(static paper => paper.Relief is 0f)
               ? Option<EffectResult>.None
               : Some<EffectResult>(input.Recolored(new Picture.Filtered(input.Straight, sectors)));
}
