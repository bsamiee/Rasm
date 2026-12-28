using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GrainNoise {
    internal static Fin<Picture> NormalScores(Picture scan, PixelExtent extent, double footprint)
        => PixelExtent.Validated(int.CreateSaturating(double.Ceiling(footprint)), int.CreateSaturating(double.Ceiling(extent.Height * footprint / extent.Width)))
            .Map(Picture (scaled) => new Picture.Filtered(
                scaled == extent ? scan : new Picture.Filtered(scan, new ImageFilter.Scale(scaled, footprint < extent.Width ? Sampling.Lanczos : Sampling.Linear)),
                new ImageFilter.NormalScores()));

    internal static Fin<Picture> Photon(Picture input, float shot, float read, float chroma, double exposure,
        Gamut working, HashSeed seed, float size, float row, PointScatter hot, Option<HotPixelResponse> response = default,
        Option<(PixelExtent Extent, Point Origin)> window = default)
        => from mix in Fault.Unless(chroma is >= 0f and <= 1f, ImagingReason.Range, chroma).Map(_ => new Vector4(new Vector3(float.Sqrt(chroma)), float.Sqrt(1f - chroma)))
           let gain = double.Exp2(-exposure)
           let photons = (float)(shot * gain * shot / Metering.MiddleGray)
           let noise = (float)double.Pow(read * gain, 2d)
           let streak = (float)(row * gain)
           from _ in Fault.Unless(
               shot >= 0f && read >= 0f && double.IsFinite(exposure) && float.IsFinite(photons) && float.IsFinite(noise), ImagingReason.Range, (shot, read, exposure))
           from sensor in Fault.Unless(size is >= 0f and < float.PositiveInfinity && row >= 0f && float.IsFinite(streak), ImagingReason.Range, (size, row))
           select (photons, noise, streak, hot.Density.Value) is (0f, 0f, 0f, 0f) ? input
               : new Picture.Positional(input,
                   new PositionalOperation.PhotonNoise(photons, noise, mix, working, seed, size, streak, hot) { Response = response, Window = window });
}
