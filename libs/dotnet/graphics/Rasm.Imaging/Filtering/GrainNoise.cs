using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Filtering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrainNoise {
    public static Fin<PixelPass> NormalScores(PixelPass scan, PixelExtent extent, double footprint) {
        double width = double.Ceiling(footprint);
        double height = double.Ceiling(extent.Height * footprint / extent.Width);
        return Fault.Unless(footprint is > 0d and < double.PositiveInfinity && width <= int.MaxValue && height <= int.MaxValue, ImagingReason.Range, footprint)
            .Bind(_ => PixelExtent.Validated((int)width, (int)height))
            .Map(PixelPass (scaled) => new PixelPass.Filtered(
                scaled == extent ? scan : new PixelPass.Filtered(scan, new ImageFilter.Scale(scaled, footprint < extent.Width ? Sampling.Lanczos : Sampling.Linear)),
                new ImageFilter.NormalScores()));
    }

    public static Fin<PixelPass> Multiplied(
        PixelPass input, Option<PixelPass> draws, Vector3 sizes, HashSeed seed, float deviation, float chroma,
        (float Shadows, float Midtones, float Highlights) weights, (float ShadowEdge, float MidtoneSpan, float HighlightSpan) bands, double exposure, Gamut working,
        Option<(PixelExtent Extent, Point Origin)> window = default)
        => from mix in Mix(chroma)
           let peak = deviation * float.Max(weights.Shadows, float.Max(weights.Midtones, weights.Highlights))
           from strength in Fault.Unless(deviation >= 0f && float.IsFinite(peak * peak), ImagingReason.Range, deviation)
           from scale in Fault.Unless(Vector3.GreaterThanOrEqualAll(sizes, Vector3.Zero) && Vector3.LessThanAll(sizes, new Vector3(float.PositiveInfinity)),
               ImagingReason.Range, sizes)
           from zones in Fault.Unless(
               weights.Shadows is >= 0f and < float.PositiveInfinity
               && weights.Midtones is >= 0f and < float.PositiveInfinity
               && weights.Highlights is >= 0f and < float.PositiveInfinity,
               ImagingReason.Range, weights)
           let gain = (float)double.Exp2(exposure)
           let spans = new Vector2(bands.ShadowEdge, bands.HighlightSpan)
           let slopes = new Vector2(gain) / Vector2.Max(spans, new Vector2(float.BitIncrement(1f) - 1f))
           let onset = (bands.ShadowEdge + bands.MidtoneSpan) / gain
           from curve in Fault.Unless(
               bands.ShadowEdge is >= 0f && bands.MidtoneSpan is >= 0f && bands.HighlightSpan is >= 0f
               && float.IsFinite(onset) && float.IsFinite(slopes.X) && float.IsFinite(slopes.Y), ImagingReason.Range, (bands, exposure))
           select deviation is 0f ? input : new PixelPass.Positional(input,
               new PositionalOperation.Grain(draws, sizes, seed, deviation * mix, working, weights, slopes, onset) { Window = window });

    public static Fin<PixelPass> Photon(PixelPass input, float shot, float read, float chroma, double exposure,
        Gamut working, HashSeed seed, float size, float row, PointScatter hot, Option<HotPixelResponse> response = default,
        Option<(PixelExtent Extent, Point Origin)> window = default)
        => from mix in Mix(chroma)
           let gain = double.Exp2(-exposure)
           let photons = (float)(shot * gain * shot / Metering.MiddleGray)
           let noise = (float)double.Pow(read * gain, 2d)
           from _ in Fault.Unless(
               shot >= 0f && read >= 0f && double.IsFinite(exposure) && float.IsFinite(photons) && float.IsFinite(noise), ImagingReason.Range, (shot, read, exposure))
           from sensor in Fault.Unless(size is >= 0f and < float.PositiveInfinity && row >= 0f && float.IsFinite((float)(row * gain)), ImagingReason.Range, (size, row))
           select (photons, noise, row, hot.Density.Value) is (0f, 0f, 0f, 0f) ? input
               : new PixelPass.Positional(input,
                   new PositionalOperation.PhotonNoise(photons, noise, mix, working, seed, size, (float)(row * gain), hot) { Response = response, Window = window });

    private static Fin<Vector4> Mix(float chroma)
        => Fault.Unless(chroma is >= 0f and <= 1f, ImagingReason.Range, chroma).Map(_ => new Vector4(new Vector3(float.Sqrt(chroma)), float.Sqrt(1f - chroma)));
}
