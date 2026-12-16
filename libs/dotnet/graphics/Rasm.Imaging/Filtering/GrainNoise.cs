using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GrainBands(float Shadows, float Midtones, float Highlights, float Edge, float Span, float Width, float Exposure);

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

    public static Fin<PixelPass> Multiplied(PixelPass input, PixelPass draws, double sigma, float deviation, float chroma, GrainBands bands, Gamut working)
        => from mix in Mix(chroma)
           from _ in Fault.Unless(float.IsFinite(deviation * deviation), ImagingReason.Range, deviation)
           from taps in Gaussian.Kernel(sigma, 2d)
           let field = taps.Length is 1 ? draws : new PixelPass.Filtered(draws, new ImageFilter.Separable(taps, taps, WrapMode.Periodic))
           select deviation is 0f ? input : new PixelPass.Positional(input, new PositionalOperation.Grain(field, deviation * mix, deviation * deviation / 2f, working, bands));

    public static Fin<PixelPass> Photon(PixelPass input, float shot, float read, float chroma, double exposure, Gamut working, HashSeed seed)
        => from mix in Mix(chroma)
           let gain = double.Exp2(-exposure)
           let photons = (float)(shot * gain * shot / Metering.MiddleGray)
           let noise = (float)double.Pow(read * gain, 2d)
           from _ in Fault.Unless(
               shot >= 0f && read >= 0f && double.IsFinite(exposure) && float.IsFinite(photons) && float.IsFinite(noise), ImagingReason.Range, (shot, read, exposure))
           select (photons, noise) is (0f, 0f) ? input : new PixelPass.Positional(input, new PositionalOperation.PhotonNoise(photons, noise, mix, working, seed));

    private static Fin<Vector4> Mix(float chroma)
        => Fault.Unless(chroma is >= 0f and <= 1f, ImagingReason.Range, chroma).Map(_ => new Vector4(new Vector3(float.Sqrt(chroma)), float.Sqrt(1f - chroma)));
}
