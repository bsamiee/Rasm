using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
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

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class TelevisionSystem {
    public static readonly TelevisionSystem Ntsc = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Ntsc)), lineRate: 4.5e6d / 286d, lines: 525, cycles: 455d / 2d, alternates: false);
    public static readonly TelevisionSystem Pal = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Pal)), lineRate: 15625d, lines: 625, cycles: 1135d / 4d + 1d / 625d, alternates: true);

    private readonly double _lineRate;

    public int Lines { get; }
    public double Cycles { get; }
    public bool Alternates { get; }

    public double Subcarrier => Cycles * 720d * _lineRate / 13.5e6d;

    public long Frame(double seconds) => (long)double.Floor(seconds * _lineRate / Lines);

    public Fin<PixelPass> CrossColor(PixelPass signal, int width, int lines, long count, float amount)
        => from _ in Fault.Unless(width > 0 && lines > 0 && float.IsFinite(amount), ImagingReason.Range, (width, lines, amount))
           from crossed in amount is 0f ? Fin.Succ(signal) : Gaussian.Kernel(width / (6d * Subcarrier)).Map(PixelPass (taps) =>
               new PixelPass.Positional(signal, new PositionalOperation.CrossColor(new PixelPass.Filtered(signal, new ImageFilter.Separable(taps, [1d], WrapMode.Clamp)), this, lines, count, amount)))
           select crossed;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VideoSignal {
    public static Fin<ImmutableArray<double>> Echo(double sigma, double delay, float share)
        => Fault.Unless(sigma >= 0d && float.IsFinite(share), ImagingReason.Range, (sigma, share))
            .Bind(_ => Gaussian.Taps(double.Abs(delay) + 3d * sigma))
            .Map(count => {
                int center = count / 2;
                double nearest = double.Abs(delay - double.Round(delay));
                double[] weights = [.. Enumerable.Range(0, count).Select(tap => double.Abs(tap - center + delay)).Select(distance =>
                    sigma is 0d ? double.Max(1d - distance, 0d)
                    : distance == nearest ? 1d
                    : double.Exp(-0.5d * ((distance - nearest) / sigma) * ((distance + nearest) / sigma)))];
                TensorPrimitives.Multiply(weights, share / TensorPrimitives.Sum<double>(weights), weights);
                weights[center] += 1d - share;
                return ImmutableCollectionsMarshal.AsImmutableArray(weights);
            });

    public static Fin<PixelPass> Decomposed(PixelPass input, YbrConfiguration ybr, Transfer encoding, Func<PixelPass, Fin<PixelPass>> planes) {
        Configuration signal = new(ybrConfig: ybr);
        ColorTransform forward = ColorTransform.Of([encoding.Encode, new ColorTransform.Affine(Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr))]);
        return from back in forward.Inverse()
               from processed in planes(new PixelPass.Point(input.Straight, forward))
               select input.Recolored(new PixelPass.Point(processed.Opaque, back));
    }

    public static Fin<PixelPass> Halation(PixelPass input, Seq<(Vector2 Sigma, float Weight)> lobes)
        => from _ in Fault.Unless(!lobes.IsEmpty, ImagingReason.NoSamples, lobes)
           from valid in lobes.Map(static (lobe, index) => Fault.Unless(float.IsFinite(lobe.Weight), ImagingReason.Range, lobe.Weight, index)).Traverse(identity).As()
           from widths in lobes.Bind(static lobe => Seq(lobe.Sigma.X, lobe.Sigma.Y)).Distinct()
               .Traverse(static width => Gaussian.Kernel(width).Map(kernel => (width, kernel))).As()
           let kernels = toHashMap(widths)
           let light = input.Straight
           let blurred = lobes.Map(lobe => (PixelPass)new PixelPass.Filtered(light, new ImageFilter.Separable(
               lobe.Weight is 1f ? kernels[lobe.Sigma.X] : [.. kernels[lobe.Sigma.X].Select(tap => tap * lobe.Weight)], kernels[lobe.Sigma.Y], WrapMode.Clamp)))
           select input.Recolored(blurred.AsEnumerable().Aggregate(static (sum, lobe) => BlendingMode.Normal.Composite(sum, lobe, 1f, [], AlphaComposition.Plus)));

    public static Fin<PixelPass> LineNoise(PixelPass signal, PixelExtent extent, int lines, double length, float lumaLevel, float chromaLevel, HashSeed seed)
        => from _ in Fault.Unless(lines > 0 && float.IsFinite(lumaLevel) && float.IsFinite(chromaLevel), ImagingReason.Range, (lines, lumaLevel, chromaLevel))
           from taps in Gaussian.Kernel(length, 2d)
           select (lumaLevel, chromaLevel) is (0f, 0f) ? signal : BlendingMode.Add.Composite(signal,
               new PixelPass.Point(new PixelPass.Filtered(new PixelPass.Generated(extent, new ProceduralField.Normals(seed, Some(lines))), new ImageFilter.Separable(taps, [1d], WrapMode.Periodic)).Opaque,
                   new ColorTransform.Affine(Matrix4x4.CreateScale(lumaLevel, chromaLevel, chromaLevel))),
               1f, []).WithAlpha(signal);
}
