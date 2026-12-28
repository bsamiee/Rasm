using System.Numerics;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QuantizationKernels {
    private static readonly ConditionalWeakTable<object, Fin<PixelTable>> s_tables = [];
    private static readonly Picture.Retained s_blueNoise = new(DitherPattern.BlueNoise.Values);

    internal static KernelRecord Uniform(QuantizationScheme.Uniform uniform)
        => Dithered(ShaderFunction.Quantized, uniform.Amount is 0f ? Dither.Off.Pattern : uniform.Pattern, uniform.Period, new Quantized {
            max_code = uniform.Levels.MaxCode, amount = uniform.Amount, evenness = uniform.Evenness, curve = Curve(uniform.Encoding),
        });

    internal static KernelRecord Posterized(Posterized posterized)
        => KernelRecord.Of(new Quantized {
            max_code = posterized.Levels.MaxCode, amount = posterized.Amount, kept_hue = posterized.PreserveHue, curve = Curve(posterized.Encoding),
            dither = new() { source = Threshold_code.dispersed, doublings = 3u, cell = posterized.Cell },
        }).Called(ShaderFunction.Quantized);

    internal static Option<KernelRecord> Palette(Palettized palette)
        => palette.Strength is 0f || palette.Pattern is DitherPattern.Rounding
            ? None
            : Some(Dithered(ShaderFunction.PaletteMapped, palette.Pattern, palette.Period, new Quantized { max_code = 1f, amount = palette.Strength, curve = Curve(new Transfer.Linear()) }));

    private static KernelRecord Dithered(ShaderFunction screened, DitherPattern pattern, uint period, Quantized record) {
        return pattern is DitherPattern.Diffusion diffusion ? Diffused(diffusion) : KernelRecord.Of(bind => record with {
            dither = pattern switch {
                DitherPattern.Rounding or DitherPattern.Diffusion => default,
                DitherPattern.WhiteNoise => new() { period = period, source = Threshold_code.white, cell = 1f },
                DitherPattern.Ordered ordered => new() { period = period, source = Threshold_code.screen, thresholds = bind(Texels(ordered, ordered.Thresholds)), cell = 1f },
                DitherPattern.Mask mask => new() {
                    period = period, source = Threshold_code.masks, thresholds = bind(mask == DitherPattern.BlueNoise ? s_blueNoise : mask.Values),
                    frames = (uint)mask.Noise.Frames, cell = 1f,
                },
            },
        }).Called(screened);

        KernelRecord Diffused(DitherPattern.Diffusion kernel) {
            (int rows, int columns) = (kernel.Weights.Height, kernel.Weights.Width);
            return KernelRecord.Of(bind => record with {
                dither = new() {
                    offset = kernel.Offset,
                    weights = bind(Fault.Unless(kernel.Weights.Length <= (long)Palette_limit.weights && rows <= (int)Dither_tile.rows && columns <= (int)Dither_tile.reach,
                        ImagingReason.Range, (rows, columns)).Bind(_ => Texels(kernel, kernel.Weights))),
                },
            }).Called(ShaderFunction.Diffused) with {
                Grid = KernelGrid.Tiles((int)Dither_tile.width, (int)Dither_tile.height),
                GroupBytes = rows * (int)Dither_tile.span * Unsafe.SizeOf<Vector3>(),
            };
        }
    }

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
