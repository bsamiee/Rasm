using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class PhosphorMask {
    public static readonly PhosphorMask ApertureGrille = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(ApertureGrille)), gap: 0f, period: new Vector2(2f, 1f));
    public static readonly PhosphorMask SlotMask = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(SlotMask)), gap: 1f / 3f, period: new Vector2(2f, 1f));
    public static readonly PhosphorMask ShadowMask = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(ShadowMask)), gap: 1f / 3f, period: new Vector2(1f, 2f));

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

    internal const double ActiveLineSeconds = 720d / 13.5e6d;

    public double Subcarrier => Cycles * ActiveLineSeconds * _lineRate;

    public long Frame(double seconds) => (long)double.Floor(seconds * _lineRate / Lines);

    public float Sweep(double seconds) {
        double frames = seconds * _lineRate / Lines;
        return (float)(frames - double.Floor(frames));
    }

    public Fin<PixelPass> CrossColor(PixelPass signal, int width, int lines, long count, float amount)
        => Fault.Unless(width > 0 && lines > 0 && float.IsFinite(amount), ImagingReason.Range, (width, lines, amount))
            .Bind(_ => amount is 0f ? signal : Gaussian.Blurred(signal, width / (6d * Subcarrier), 0d, WrapMode.Clamp)
                .Map(PixelPass (lowpass) => new PixelPass.Positional(signal, new PositionalOperation.CrossColor(lowpass, this, lines, count, amount))));
}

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

    public static Fin<PixelPass> Decomposed(PixelPass input, YbrConfiguration ybr, Transfer encoding, Func<PixelPass, Fin<PixelPass>> planes) {
        Configuration signal = new(ybrConfig: ybr);
        ColorTransform forward = ColorTransform.Of([encoding.Encode, new ColorTransform.Affine(Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr))]);
        return from back in forward.Inverse()
               from processed in planes(new PixelPass.Point(input.Straight, forward))
               select input.Recolored(new PixelPass.Point(processed.Opaque, back));
    }

    public static Fin<PixelPass> Halation(PixelPass input, Seq<(Vector2 Sigma, float Weight)> lobes)
        => from _ in Fault.Unless(!lobes.IsEmpty, ImagingReason.NoSamples, lobes)
           let light = input.Straight
           from blurred in lobes.Map((lobe, index) =>
               Fault.Unless(float.IsFinite(lobe.Weight), ImagingReason.Range, lobe.Weight, index)
                   .Bind(_ => Gaussian.Blurred(light, lobe.Sigma.X, lobe.Sigma.Y, WrapMode.Clamp))
                   .Map(spread => lobe.Weight is 1f ? spread : new PixelPass.Point(spread, new ColorTransform.Affine(Matrix4x4.CreateScale(lobe.Weight)))))
               .Traverse(identity).As()
           select input.Recolored(blurred.AsEnumerable().Aggregate(static (sum, lobe) => BlendingMode.Normal.Composite(sum, lobe, 1f, [], AlphaComposition.Plus)));

    public static Fin<double> Bandwidth(Option<ShortSideLength> length, Option<Frequency> cutoff, PixelExtent extent)
        => length.Match(
            Some: held => held.Pixels(extent),
            None: () => cutoff.Match<Fin<double>>(
                Some: frequency => (double)frequency.Hertz is > 0d and < double.PositiveInfinity and var hertz
                    ? double.Sqrt(double.Log(2d)) * extent.Width / (double.Tau * hertz * TelevisionSystem.ActiveLineSeconds)
                    : Fault.Of(ImagingReason.Range, frequency),
                None: static () => 0d));
}
