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

    internal static KernelDispatch Uniform(QuantizationScheme.Uniform uniform)
        => Dithered(uniform, uniform.Amount is 0f ? Dither.Off : uniform.Method, uniform.Period, dither => new Uniform_parameters {
            max_code = uniform.Levels.MaxCode, amount = uniform.Amount, evenness = uniform.Evenness, curve = Curve(uniform.Encoding), dither = dither,
        });

    internal static KernelDispatch Posterized(QuantizationScheme.Posterized posterized)
        => Parameters.Of(bind => new Posterized_parameters {
            steps = new() {
                max_code = posterized.Levels.MaxCode, amount = posterized.Amount, curve = Curve(posterized.Encoding), dither = Screened(ThresholdMap.Bayer8, 0u, bind),
            },
            preserve_hue = posterized.PreserveHue, cell = posterized.Cell,
        }).Called(posterized);

    internal static Option<KernelDispatch> Palette(QuantizationScheme.Palette palette)
        => palette.Strength is 0f || palette.Method.Pattern.Match(Left: static thresholds => thresholds is ThresholdMap.Rounding, Right: static _ => false)
            ? None
            : Some(Dithered(palette, palette.Method, palette.Period, dither => new Palette_parameters { strength = palette.Strength, dither = dither }));

    private static KernelDispatch Dithered<T>(QuantizationScheme operation, Dither method, uint period, Func<Dither_parameters, T> record) where T : unmanaged
        => method.Pattern.Match(
            Left: thresholds => Parameters.Of(bind => record(Screened(thresholds, period, bind)))
                .Called(operation, thresholds is ThresholdMap.Mask ? new ThresholdMap.BlueNoise() : thresholds),
            Right: diffusion => {
                (int rows, int columns) = (diffusion.Weights.Height, diffusion.Weights.Width);
                return Parameters.Of(bind => record(new() { weights = bind(Fault.Unless(diffusion.Weights.Length <= (long)Palette_limit.weights && diffusion.Weights.Height <= (int)Dither_tile.rows && diffusion.Weights.Width <= (int)Dither_tile.span,
                    ImagingReason.Range, (diffusion.Weights.Height, diffusion.Weights.Width)).Bind(_ => Texels(diffusion, diffusion.Weights))), offset = diffusion.Offset })).Called(operation, diffusion) with {
                    GroupLimit = Some(new MTLSize((nint)Dither_tile.rows, 1, 1)),
                    Block = ((int)Dither_tile.width, (int)Dither_tile.height),
                    ThreadgroupMemory = Some((nuint)(rows * (int)Dither_tile.span * Unsafe.SizeOf<Vector3>())),
                    WorkUnits = (long)Dither_tile.span * (long)Dither_tile.rows * (1L + (long)rows * columns),
                };
            });

    private static Dither_parameters Screened(ThresholdMap thresholds, uint period, Func<TextureBinding, metal_table_texture> bind)
        => thresholds switch {
            ThresholdMap.Rounding => default,
            ThresholdMap.WhiteNoise or ThresholdMap.BlueNoise => new() { period = period },
            ThresholdMap.Ordered ordered => new() { period = period, thresholds = bind(Texels(ordered, ordered.Thresholds)) },
            ThresholdMap.Mask mask => new() { period = period, thresholds = bind(mask.Values), frames = (uint)mask.Noise.Frames },
        };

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
