using System.Numerics;
using System.Runtime.CompilerServices;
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
    private static readonly ConditionalWeakTable<DitherPattern.Ordered, Fin<PixelTable>> s_screens = [];

    // --- [STEPS]

    internal static KernelRecord Uniform(QuantizationScheme.Uniform uniform) {
        DitherPattern pattern = uniform.Amount is 0f ? Dither.Off : uniform.Pattern;
        return KernelRecord.Of(bind => Rounding(uniform) with {
            dither = Thresholds(pattern, uniform.Period) with {
                thresholds = pattern switch {
                    DitherPattern.Ordered ordered => bind(Screen(ordered)),
                    DitherPattern.Mask mask => bind(new Picture.Retained(mask.Values)),
                    DitherPattern.Rounding or DitherPattern.WhiteNoise or DitherPattern.Diffusion => default,
                },
            },
        }).Called(ShaderFunction.Quantized);
    }

    internal static KernelRecord Posterized(Posterized posterized)
        => KernelRecord.Of(new Quantized {
            max_code = posterized.Levels.MaxCode, amount = posterized.Amount, kept_hue = posterized.PreserveHue, curve = Curve(posterized.Encoding),
            dither = new() { source = Threshold_code.dispersed, doublings = 3u, cell = posterized.Cell },
        }).Called(ShaderFunction.Quantized);

    // --- [PASSES]

    internal static IO<Unit> Diffused(CommandScope scope, QuantizationScheme.Uniform uniform, MPSImage input, MPSImage destination)
        => Planned(scope, Rounding(uniform), uniform.Pattern, uniform.Period, input, None, destination);

    internal static IO<Unit> Painted(CommandScope scope, Palettized palette, MPSImage input, MPSImage destination) {
        DitherPattern pattern = palette.Strength is 0f ? Dither.Off : palette.Pattern;
        return (from entries in palette.Source switch {
            PaletteSource.Reduced reduced => Reduced(scope, input, reduced.Count),
            PaletteSource.Mapped mapped => scope.Image(mapped.Lights),
        }
                let colors = (long)entries.Width * (long)entries.Height
                from held in IO.lift(Fault.Unless(colors <= (long)(pattern is DitherPattern.Diffusion ? Palette_limit.cached : Palette_limit.entries), ImagingReason.Range, colors))
                from written in Planned(scope, new Quantized { max_code = 1f, amount = pattern is DitherPattern.Rounding ? 0f : palette.Strength, curve = Curve(new Transfer.Linear()) },
                    pattern, palette.Period, input, Some(entries), destination)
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

    private static unsafe IO<Unit> Planned(
        CommandScope scope, Quantized rounding, DitherPattern pattern, uint period, MPSImage input, Option<MPSImage> palette, MPSImage destination) {
        float[] weights = pattern is DitherPattern.Diffusion spread ? [.. spread.Weights.ToArray().Cast<float>()] : [];
        uint columns = pattern is DitherPattern.Diffusion { Weights.Width: var width } ? (uint)width : 0u;
        return from extent in IO.lift(input.Dimensions)
               from thresholds in pattern switch {
                   DitherPattern.Ordered ordered => IO.lift(Screen(ordered)).Bind(scope.Table).Map(Some),
                   DitherPattern.Mask mask => scope.Image(new Picture.Retained(mask.Values)).Map(Some),
                   DitherPattern.Rounding or DitherPattern.WhiteNoise or DitherPattern.Diffusion => IO.pure(Option<MPSImage>.None),
               }
               from rounded in scope.Record(nameof(Planners.imaging_dither_plan), pins => new imaging_dither {
                   rounding = rounding with { dither = Thresholds(pattern, period) }, weights = pins.Of<float>(weights), weight_count = (nuint)weights.Length, columns = columns,
               }, extent, ((uint)imaging_dither_role.picture, destination), [
                   ((uint)imaging_dither_role.scene, Some(input)), ((uint)imaging_dither_role.palette, palette), ((uint)imaging_dither_role.thresholds, thresholds),
               ])
               select rounded;
    }

    // --- [RECORDS]

    private static Quantized Rounding(QuantizationScheme.Uniform uniform)
        => new() { max_code = uniform.Levels.MaxCode, amount = uniform.Amount, evenness = uniform.Evenness, curve = Curve(uniform.Encoding) };

    private static Dither_parameters Thresholds(DitherPattern pattern, uint period)
        => pattern switch {
            DitherPattern.Rounding => default,
            DitherPattern.WhiteNoise => new() { period = period, source = Threshold_code.white, cell = 1f },
            DitherPattern.Ordered => new() { period = period, source = Threshold_code.screen, cell = 1f },
            DitherPattern.Mask mask => new() { period = period, source = Threshold_code.masks, frames = (uint)mask.Noise.Frames, cell = 1f },
            DitherPattern.Diffusion diffusion => new() { offset = diffusion.Offset },
        };

    private static Fin<PixelTable> Screen(DitherPattern.Ordered pattern)
        => s_screens.GetValue(pattern, static held => PixelTable.Validated([.. held.Thresholds.ToArray().Cast<float>().Select(Vector4.CreateScalar)], held.Thresholds.Width));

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
