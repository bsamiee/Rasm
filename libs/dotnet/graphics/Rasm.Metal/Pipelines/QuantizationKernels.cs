using System.Numerics;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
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

    internal static IO<Unit> Painted(CommandScope scope, Palettized palette, MPSImage input, MPSImage destination) {
        DitherPattern pattern = palette.Strength is 0f ? Dither.Off.Pattern : palette.Pattern;
        KernelRecord record = Dithered(ShaderFunction.PaletteMapped, pattern, palette.Period, new Quantized {
            max_code = 1f, amount = pattern is DitherPattern.Rounding ? 0f : palette.Strength, curve = Curve(new Transfer.Linear()),
        });
        return (from entries in palette.Source switch {
                    PaletteSource.Reduced reduced => Reduced(scope, input, reduced.Count),
                    PaletteSource.Mapped mapped => scope.Image(mapped.Lights),
                }
                let colors = (long)entries.Width * (long)entries.Height
                from held in IO.lift(Fault.Unless(colors <= (long)(record.GroupBytes > 0 ? Palette_limit.cached : Palette_limit.entries), ImagingReason.Range, colors))
                from written in scope.Dispatch(record, destination, [input, entries])
                select written).Bracket();
    }

    private static unsafe IO<MPSImage> Reduced(CommandScope scope, MPSImage input, int count)
        => from extent in input.Colored
           from strip in IO.lift(PixelExtent.Validated(count, 1))
           from entries in scope.Scratch(strip)
           from found in scope.Record(nameof(Planners.imaging_measurement_plan), pins => new imaging_measurement {
               rows = pins.Of<Imaging_measured>(new[] { Statistics.Colors(Statistics.Whole(extent), None, stored: true) with { coverage = 1u } }), row_count = 1,
               palette = pins.Of<imaging_palette>(new[] {
                   new imaging_palette { count = (uint)count, turns = 20u, samples = uint.CreateSaturating(count * (long)Palette_limit.cluster_samples) },
               }),
           }, extent, ((uint)imaging_measurement_role.entries, entries), [((uint)imaging_measurement_role.picture, Some(input))])
           select (MPSImage)entries;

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
