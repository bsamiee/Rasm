using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Video;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VideoSignal {
    public static Fin<ImmutableArray<double>> Echo(double sigma, double delay, float share)
        => Fault.Unless(sigma >= 0d && float.IsFinite(share), ImagingReason.Range, (sigma, share))
            .Bind(_ => Gaussian.Taps(double.Abs(delay) + 3d * sigma))
            .Map(count => {
                int center = count / 2;
                double nearest = double.Abs(double.Ieee754Remainder(delay, 1d));
                double[] weights = [.. Enumerable.Range(0, count).Select(tap => double.Abs(tap - center + delay)).Select(distance =>
                    sigma is 0d ? double.Max(1d - distance, 0d)
                    : distance == nearest ? 1d
                    : double.Exp(-0.5d * ((distance - nearest) / sigma) * ((distance + nearest) / sigma)))];
                TensorPrimitives.Multiply(weights, share / TensorPrimitives.Sum(weights), weights);
                weights[center] += 1d - share;
                return ImmutableCollectionsMarshal.AsImmutableArray(weights);
            });

    public static Fin<Picture> Decomposed(Picture input, YbrConfiguration ybr, Transfer encoding, Func<Picture, Fin<Picture>> planes) {
        Configuration signal = new(ybrConfig: ybr);
        ColorTransform forward = ColorTransform.Of([encoding.Encode, new ColorTransform.Affine(Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr))]);
        return from back in forward.Inverse()
               from processed in planes(new Picture.Point(input.Straight, forward))
               select input.Recolored(new Picture.Point(processed.Opaque, back));
    }

    public static Fin<Picture> Halation(Picture input, Seq<(Vector2 Sigma, float Weight)> lobes)
        => from _ in Fault.Unless(!lobes.IsEmpty, ImagingReason.NoSamples, lobes)
           let light = input.Straight
           from blurred in lobes.Map((lobe, index) =>
               Fault.Unless(float.IsFinite(lobe.Weight), ImagingReason.Range, lobe.Weight, index)
                   .Bind(_ => Gaussian.Blurred(light, lobe.Sigma.X, lobe.Sigma.Y, WrapMode.Clamp))
                   .Map(spread => lobe.Weight is 1f ? spread : new Picture.Point(spread, new ColorTransform.Affine(Matrix4x4.CreateScale(lobe.Weight)))))
               .Traverse(identity).As()
           select input.Recolored(blurred.AsEnumerable().Aggregate(static (sum, lobe) => BlendingMode.Normal.Composite(sum, lobe, 1f, [], AlphaComposition.Plus)));
}
