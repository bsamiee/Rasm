using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QuantizationKernels {
    private static readonly ConditionalWeakTable<object, Fin<PixelTable>> s_tables = [];

    internal static KernelDispatch Uniform(QuantizationScheme.Uniform uniform)
        => Dithered(uniform, uniform.Amount is 0f ? Dither.Off : uniform.Method, uniform.Period, dither => new Uniform_parameters {
            max_code = uniform.Levels.MaxCode, amount = uniform.Amount, dither = dither,
        });

    internal static KernelDispatch Posterized(QuantizationScheme.Posterized posterized)
        => Parameters.Of(bind => new Posterized_parameters {
            max_code = posterized.Levels.MaxCode, amount = posterized.Amount, preserve_hue = posterized.PreserveHue, cell = posterized.Cell,
            thresholds = posterized.Amount is 0f ? default : Thresholds(ThresholdMap.Bayer8, bind),
        }).Called(posterized);

    internal static Option<KernelDispatch> Palette(QuantizationScheme.Palette palette)
        => palette.Strength is 0f || palette.Method.Pattern.Match(Left: static thresholds => thresholds is ThresholdMap.Rounding, Right: static _ => false)
            ? None
            : Some(Dithered(palette, palette.Method, palette.Period, dither => new Palette_parameters { strength = palette.Strength, dither = dither }));

    private static KernelDispatch Dithered<T>(QuantizationScheme operation, Dither method, uint period, Func<Dither_parameters, T> record) where T : unmanaged
        => method.Pattern.Match(
            Left: thresholds => Parameters.Of(bind => record(thresholds is ThresholdMap.Rounding ? default :
                new Dither_parameters { thresholds = Thresholds(thresholds, bind), period = period })).Called(operation, thresholds),
            Right: diffusion => {
                Parameters parameters = Parameters.Of(bind => record(new Dither_parameters {
                    weights = bind(Texels(diffusion, diffusion.Weights)), offset = diffusion.Offset,
                }));
                int rows = int.Min(diffusion.Weights.Height, (int)Dither_tile.rows);
                int columns = int.Min(diffusion.Weights.Width, (int)Dither_tile.span);
                return parameters.Called(operation, diffusion) with {
                    GroupLimit = Some(new MTLSize((nint)Dither_tile.rows, 1, 1)),
                    Block = ((int)Dither_tile.width, (int)Dither_tile.height),
                    ThreadgroupMemory = Some((nuint)(rows * (int)Dither_tile.span * Unsafe.SizeOf<Vector3>())),
                    WorkUnits = (long)Dither_tile.span * (long)Dither_tile.rows * (1L + (long)rows * columns),
                };
            });

    private static Fin<PixelTable> Texels(object pattern, ReadOnlyMemory2D<float> samples)
        => s_tables.GetOrAdd(pattern, static (_, values) => {
            Vector4[] texels = new Vector4[values.Length];
            toSeq(Range(0, values.Height)).Iter(row => {
                Span<float> lanes = MemoryMarshal.Cast<Vector4, float>(texels.AsSpan(row * values.Width, values.Width));
                values.Span.GetRowSpan(row).AsSpan2D(values.Width, 1).CopyTo(lanes.AsSpan2D(values.Width, Unsafe.SizeOf<Vector4>() / sizeof(float))[.., ..1]);
            });
            return PixelTable.Validated(ImmutableCollectionsMarshal.AsImmutableArray(texels), values.Width);
        }, samples);

    private static metal_table_texture Thresholds(ThresholdMap thresholds, Func<TextureBinding, metal_table_texture> bind)
        => thresholds switch {
            ThresholdMap.Rounding or ThresholdMap.WhiteNoise => default,
            ThresholdMap.Ordered ordered => bind(Texels(ordered, ordered.Thresholds)),
            ThresholdMap.BlueNoise => bind(ThresholdMap.BlueNoise.Texture),
        };
}
