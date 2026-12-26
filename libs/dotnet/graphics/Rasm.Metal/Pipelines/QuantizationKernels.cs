using System.Numerics;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QuantizationKernels {
    private static readonly ConditionalWeakTable<object, Fin<PixelTable>> s_tables = [];
    private static readonly PixelPass.Retained s_blueNoise = new(ThresholdMap.BlueNoise.Default.Values);

    internal static KernelDispatch Uniform(QuantizationScheme.Uniform uniform)
        => Dithered("quantized", uniform.Amount is 0f ? Dither.Off : uniform.Method, uniform.Period, new Quantized {
            max_code = uniform.Levels.MaxCode, amount = uniform.Amount, evenness = uniform.Evenness, curve = Curve(uniform.Encoding),
        });

    internal static KernelDispatch Posterized(QuantizationScheme.Posterized posterized)
        => Parameters.Of(new Quantized {
            max_code = posterized.Levels.MaxCode, amount = posterized.Amount, kept_hue = posterized.PreserveHue, curve = Curve(posterized.Encoding),
            dither = new() { source = Threshold_code.dispersed, doublings = 3u, cell = posterized.Cell },
        }).Called("quantized");

    internal static Option<KernelDispatch> Palette(QuantizationScheme.Palette palette)
        => palette.Strength is 0f || palette.Method.Pattern.Match(Left: static thresholds => thresholds is ThresholdMap.Rounding, Right: static _ => false)
            ? None
            : Some(Dithered("palette_mapped", palette.Method, palette.Period, new Quantized { max_code = 1f, amount = palette.Strength, curve = Curve(new Transfer.Linear()) }));

    private static KernelDispatch Dithered(string screened, Dither method, uint period, Quantized record)
        => method.Pattern.Match(
            Left: thresholds => Parameters.Of(bind => record with {
                dither = thresholds switch {
                    ThresholdMap.Rounding => default,
                    ThresholdMap.WhiteNoise => new() { period = period, source = Threshold_code.white, cell = 1f },
                    ThresholdMap.BlueNoise => Masked(period, bind(s_blueNoise), ThresholdMap.BlueNoise.Default.Noise.Frames),
                    ThresholdMap.Ordered ordered => new() { period = period, source = Threshold_code.screen, thresholds = bind(Texels(ordered, ordered.Thresholds)), cell = 1f },
                    ThresholdMap.Mask mask => Masked(period, bind(mask.Values), mask.Noise.Frames),
                },
            }).Called(screened),
            Right: diffusion => {
                (int rows, int columns) = (diffusion.Weights.Height, diffusion.Weights.Width);
                return Parameters.Of(bind => record with {
                    dither = new() {
                        offset = diffusion.Offset,
                        weights = bind(Fault.Unless(diffusion.Weights.Length <= (long)Palette_limit.weights && rows <= (int)Dither_tile.rows && columns <= (int)Dither_tile.reach,
                            ImagingReason.Range, (rows, columns)).Bind(_ => Texels(diffusion, diffusion.Weights))),
                    },
                }).Called("diffused") with {
                    Collective = Some(new ThreadgroupShape(new MTLSize((nint)Dither_tile.rows, 1, 1))),
                    Block = ((int)Dither_tile.width, (int)Dither_tile.height),
                    ThreadgroupMemory = Some((nuint)(rows * (int)Dither_tile.span * Unsafe.SizeOf<Vector3>())),
                    WorkUnits = (long)Dither_tile.span * (long)Dither_tile.rows * (1L + (long)rows * columns),
                };
            });

    private static Dither_parameters Masked(uint period, metal_table_texture values, int frames)
        => new() { period = period, source = Threshold_code.masks, thresholds = values, frames = (uint)frames, cell = 1f };

    private static Fin<PixelTable> Texels(object pattern, ReadOnlyMemory2D<float> samples)
        => s_tables.GetOrAdd(pattern, static (_, values) => PixelTable.Validated([.. values.ToArray().Cast<float>().Select(Vector4.CreateScalar)], values.Width), samples);

    private static Code_curve Curve(Transfer encoding)
        => encoding switch {
            Transfer.Linear => new() { kind = Code_curve_code.power, exponent = 1f },
            Transfer.Gamma gamma => new() { kind = Code_curve_code.power, exponent = gamma.Exponent, offset = gamma.Offset },
            Transfer.Pq => new() { kind = Code_curve_code.pq },
            Transfer.Hlg => new() { kind = Code_curve_code.hlg },
            Transfer.AcesCc => new() { kind = Code_curve_code.logarithmic, exponent = 17.52f },
            Transfer.Log { Curve: var curve } => new() { kind = Code_curve_code.logarithmic, exponent = float.Log2(curve.Base) / curve.LogSideSlope.X },
        };
}
