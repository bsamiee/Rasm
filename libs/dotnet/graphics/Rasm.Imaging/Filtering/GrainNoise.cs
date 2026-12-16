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
    public static Fin<PixelPass> NormalScores(PixelPass scan, PixelExtent extent, double footprint)
        => PixelExtent.Validated(int.CreateSaturating(double.Ceiling(footprint)), int.CreateSaturating(double.Ceiling(extent.Height * footprint / extent.Width)))
            .Map(PixelPass (scaled) => new PixelPass.Filtered(
                new PixelPass.Filtered(scan, new ImageFilter.Scale(scaled, footprint < extent.Width ? Sampling.Lanczos : Sampling.Linear)), new ImageFilter.NormalScores()));

    public static Fin<PixelPass> Multiplied(PixelPass input, PixelPass draws, double sigma, float deviation, float chroma, GrainBands bands, Gamut working)
        => from mix in Mix(chroma)
           from taps in Gaussian.Kernel(sigma, 2d)
           select (PixelPass)new PixelPass.Positional(input,
               new PositionalOperation.Grain(new PixelPass.Filtered(draws, new ImageFilter.Separable(taps, taps, WrapMode.Periodic)), deviation * mix, deviation * deviation / 2f, working, bands));

    public static Fin<PixelPass> Photon(PixelPass input, float shot, float read, float chroma, double exposure, Gamut working, HashSeed seed)
        => Mix(chroma).Map(PixelPass (mix) => new PixelPass.Positional(input,
            new PositionalOperation.PhotonNoise(shot * shot / (float.Exp2((float)exposure) * Metering.MiddleGray), read * read / float.Exp2(2f * (float)exposure), mix, working, seed)));

    private static Fin<Vector4> Mix(float chroma)
        => Fault.Unless(chroma is >= 0f and <= 1f, ImagingReason.Range, chroma).Map(_ => new Vector4(new Vector3(float.Sqrt(chroma)), float.Sqrt(1f - chroma)));
}
