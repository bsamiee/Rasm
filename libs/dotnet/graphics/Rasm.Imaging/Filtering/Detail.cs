using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GrainBands(float Shadows, float Midtones, float Highlights, float Edge, float Span, float Width, float Exposure);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalContrast {
    private static readonly ImmutableArray<float> Cross = [float.MaxValue, 0f, float.MaxValue, 0f, 0f, 0f, float.MaxValue, 0f, float.MaxValue];

    public static PixelPass Sharpened(PixelPass input, float amount, double exposure, Gamut working) {
        Vector3 luma = working.Luminance;
        PixelPass levels = new PixelPass.Point(input, new ColorTransform.Affine(new Matrix4x4(luma.X, -luma.X, 0f, 0f, luma.Y, -luma.Y, 0f, 0f, luma.Z, -luma.Z, 0f, 0f, 0f, 0f, 0f, 1f))).Opaque;
        return new PixelPass.Positional(input, new PositionalOperation.Sharpen(
            new PixelPass.Filtered(input, new ImageFilter.Laplacian()),
            BlendingMode.Subtract.Composite(new PixelPass.Filtered(levels, new ImageFilter.Dilate(3, 3, Cross)), levels, 1f, [], PixelAlphaCompositionMode.Src),
            amount, float.Exp2((float)exposure)));
    }
}

public static class GrainNoise {
    public static Fin<PixelPass> NormalScores(PixelPass scan, PixelExtent extent, double footprint) {
        (double width, double height) = (double.Ceiling(footprint), double.Ceiling(extent.Height * footprint / extent.Width));
        return from _ in Fault.Unless(width * height <= System.Array.MaxLength, ImagingReason.Oversize, (width, height))
               from scaled in PixelExtent.Validated((int)width, (int)height)
               select (PixelPass)new PixelPass.Filtered(new PixelPass.Filtered(scan, new ImageFilter.Scale(scaled, footprint < extent.Width ? Sampling.Lanczos : Sampling.Linear)), new ImageFilter.NormalScores());
    }

    public static Fin<PixelPass> Multiplied(PixelPass input, PixelPass draws, double sigma, float deviation, float chroma, GrainBands bands, Gamut working) =>
        Gaussian.Kernel(sigma, 2d).Map(PixelPass (taps) => new PixelPass.Positional(input,
            new PositionalOperation.Grain(new PixelPass.Filtered(draws, new ImageFilter.Separable(taps, taps, WrapMode.Mirror)), deviation * Mix(chroma), deviation * deviation / 2f, working, bands)));

    public static PixelPass Photon(PixelPass input, float shot, float read, float chroma, double exposure, Gamut working, HashSeed seed) =>
        new PixelPass.Positional(input,
            new PositionalOperation.PhotonNoise(shot * shot / (float.Exp2((float)exposure) * Metering.MiddleGray), read * read / float.Exp2(2f * (float)exposure), Mix(chroma), working, seed));

    private static Vector4 Mix(float chroma) => new(new Vector3(float.Sqrt(chroma)), float.Sqrt(1f - chroma));
}

public static class Kuwahara {
    public static PixelPass Quadrants(PixelPass input, double radius) => input.Recolored(new PixelPass.Filtered(input.Straight, new ImageFilter.KuwaharaQuadrants(radius)));

    public static Fin<PixelPass> Sectors(PixelPass input, double radius, double uniformity, float sharpness, float eccentricity) =>
        Fault.Unless(double.Ceiling((1d + eccentricity) * radius) + 1d <= int.MaxValue, ImagingReason.Oversize, (radius, eccentricity))
            .Map(_ => input.Recolored(new PixelPass.Filtered(input.Straight, new ImageFilter.KuwaharaSectors(radius, uniformity, sharpness, eccentricity))));
}
