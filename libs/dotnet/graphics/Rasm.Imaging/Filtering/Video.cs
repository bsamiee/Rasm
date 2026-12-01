using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using SixLabors.ImageSharp.PixelFormats;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class PhosphorMask {
    public static readonly PhosphorMask ApertureGrille = new("aperture-grille", gap: 0f, period: new Vector2(2f, 1f));
    public static readonly PhosphorMask SlotMask = new("slot-mask", gap: 1f / 3f, period: new Vector2(2f, 1f));
    public static readonly PhosphorMask ShadowMask = new("shadow-mask", gap: 1f / 3f, period: new Vector2(1f, 2f));

    public float Gap { get; }
    public Vector2 Period { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class TelevisionSystem {
    public static readonly TelevisionSystem Ntsc = new(lineRate: 4.5e6d / 286d, lines: 525, cycles: 455d / 2d, alternates: false);
    public static readonly TelevisionSystem Pal = new(lineRate: 15625d, lines: 625, cycles: (1135d / 4d) + (1d / 625d), alternates: true);

    private const double ActiveSamples = 720d;
    private const double SamplingRate = 13.5e6d;

    private readonly double lineRate;

    public int Lines { get; }
    public double Cycles { get; }
    public bool Alternates { get; }

    public double Subcarrier => Cycles * ActiveSamples * lineRate / SamplingRate;

    public long Frame(double seconds) => (long)double.Floor(seconds * lineRate / Lines);

    public Fin<PixelPass> CrossColor(PixelPass signal, int width, int lines, long count, float amount) =>
        Gaussian.Kernel(width / (6d * Subcarrier)).Map(PixelPass (taps) =>
            new PixelPass.Positional(signal, new PositionalOperation.CrossColor(new PixelPass.Filtered(signal, new ImageFilter.Separable(taps, [1d], WrapMode.Clamp)), this, lines, count, amount)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Video {
    public static Fin<ImmutableArray<double>> Echo(double sigma, double delay, float share) =>
        Fault.Unless(sigma >= 0d, ImagingReason.Range, sigma).Bind(_ => Gaussian.Taps(double.Abs(delay) + (3d * sigma))).Map(count => {
            double nearest = double.Abs(delay - double.Round(delay, MidpointRounding.ToEven));
            double[] shape = [.. Enumerable.Range(0, count).Select(tap => double.Abs(tap - (count / 2) + delay))
                .Select(distance => sigma > 0d ? double.Exp(((nearest * nearest) - (distance * distance)) / (2d * sigma * sigma)) : double.Max(1d - distance, 0d))];
            TensorPrimitives.Multiply(shape, share / TensorPrimitives.Sum(shape), shape);
            shape[count / 2] += 1d - share;
            return ImmutableCollectionsMarshal.AsImmutableArray(shape);
        });

    public static Fin<PixelPass> Decomposed(PixelPass input, YbrConfiguration ybr, Transfer encoding, Func<PixelPass, Fin<PixelPass>> planes) {
        Configuration signal = new(ybrConfig: ybr);
        ColorTransform forward = ColorTransform.Of([encoding.Encode, new ColorTransform.Affine(Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr))]);
        return from back in forward.Inverse()
               from processed in planes(new PixelPass.Point(input.Straight, forward))
               select input.Recolored(new PixelPass.Point(processed.Opaque, back));
    }

    public static Fin<PixelPass> Halation(PixelPass input, Seq<(Vector2 Sigma, float Weight)> lobes) =>
        from blurred in lobes.Traverse(lobe =>
            from row in Gaussian.Kernel(lobe.Sigma.X)
            from column in Gaussian.Kernel(lobe.Sigma.Y)
            select (PixelPass)new PixelPass.Filtered(input.Straight, new ImageFilter.Separable([.. row.Select(tap => tap * lobe.Weight)], column, WrapMode.Clamp))).As()
        from first in blurred.Head.ToFin(Fault.Of(ImagingReason.Empty, lobes))
        select input.Recolored(blurred.Tail.Fold(first, static (sum, lobe) => BlendingMode.Normal.Composite(sum, lobe, 1f, [], PixelAlphaCompositionMode.Plus)));

    public static Fin<PixelPass> LineNoise(PixelPass signal, PixelExtent extent, int lines, double length, float lumaLevel, float chromaLevel, HashSeed seed) =>
        Gaussian.Kernel(length, 2d).Map(PixelPass (taps) => BlendingMode.Add.Composite(signal,
            new PixelPass.Point(new PixelPass.Filtered(new PixelPass.Generated(extent, new ProceduralField.Normals(seed, Some(lines))), new ImageFilter.Separable(taps, [1d], WrapMode.Periodic)).Opaque,
                new ColorTransform.Affine(Matrix4x4.CreateScale(lumaLevel, chromaLevel, chromaLevel))),
            1f, []).WithAlpha(signal));
}
