using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Kuwahara {
    public static Fin<int> SectorWidth(VaryingNumber radius, float eccentricity) {
        double stretch = 1d + eccentricity;
        return stretch is > 0d and < double.PositiveInfinity
            ? Gaussian.Taps(radius.Magnitude * double.Max(stretch, 1d / stretch))
            : Fault.Of(ImagingReason.Range, eccentricity);
    }

    public static Fin<Picture> Sectors(
        Picture input, VaryingNumber radius, double uniformity, float sharpness, float eccentricity, float impasto, Option<KuwaharaFinish> finish = default)
        => from span in SectorWidth(radius, eccentricity)
           from valid in Fault.Unless(uniformity is >= 0d and < double.PositiveInfinity && float.IsFinite(sharpness) && impasto is >= 0f and <= 4f,
               ImagingReason.Range, (uniformity, sharpness, impasto))
           select span is 1 && impasto is 0f && finish.ForAll(static paper => paper.Relief is 0f)
               ? input
               : input.Recolored(new Picture.Filtered(input.Straight, new ImageFilter.KuwaharaSectors(radius, uniformity, sharpness, eccentricity, impasto, finish)));
}
