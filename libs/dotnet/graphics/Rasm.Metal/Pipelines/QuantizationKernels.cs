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
    private static readonly ConditionalWeakTable<DitherPattern.Ordered, Fin<PixelFrame>> s_screens = [];

    // --- [STEPS]

    internal static KernelRecord Uniform(QuantizationScheme.Uniform uniform)
        => KernelRecord.Of(bind => Rounding(uniform) with {
            dither = Thresholds(uniform.Pattern, uniform.Period) with {
                cell = uniform.Cell,
                thresholds = uniform.Amount is 0f ? default : uniform.Pattern switch {
                    DitherPattern.Ordered ordered => bind(Screen(ordered)),
                    DitherPattern.Noise { Values: var values } => values.Map(mask => bind(new Picture.Retained(mask))).IfNone(default(metal_table_texture)),
                    DitherPattern.Diffusion => default,
                },
            },
        }).Called(ShaderFunction.Quantized);

    // --- [PASSES]

    internal static IO<Unit> Diffused(CommandScope scope, QuantizationScheme.Uniform uniform, MPSImage input, MPSImage destination)
        => Planned(scope, Rounding(uniform), uniform.Pattern, uniform.Period, input, None, destination);

    internal static IO<Unit> Painted(CommandScope scope, QuantizationScheme.Palettized palette, MPSImage input, MPSImage destination) {
        DitherPattern pattern = palette.Strength is 0f ? Dither.Off : palette.Pattern;
        return (from entries in palette.Colors.Match(Left: count => Reduced(scope, input, count), Right: lights => scope.Image(lights))
                let colors = (long)entries.Width * (long)entries.Height
                from held in IO.lift(Fault.Unless(colors <= (long)(pattern is DitherPattern.Diffusion ? Palette_limit.cached : Palette_limit.entries), ImagingReason.Range, colors))
                from written in Planned(scope, new Quantized { max_code = 1f, amount = palette.Strength },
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
                   DitherPattern.Noise { Values: var values } => values.Traverse(mask => scope.Image(new Picture.Retained(mask))).As(),
                   DitherPattern.Diffusion => IO.pure(Option<MPSImage>.None),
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
        => new() { max_code = uniform.Levels.MaxCode, amount = uniform.Amount, evenness = uniform.Evenness, kept_hue = uniform.PreserveHue, curve = ColorKernels.Curve(uniform.Encoding, Gamut.Rec2020) };

    private static Dither_parameters Thresholds(DitherPattern pattern, uint period)
        => pattern switch {
            DitherPattern.Ordered => new() { period = period, source = Threshold_code.screen, cell = 1f },
            DitherPattern.Noise { Tile: var tile } => tile.Map(static held => new Dither_parameters { source = Threshold_code.masks, frames = (uint)held.Mask.Frames })
                .IfNone(new Dither_parameters { source = Threshold_code.white }) with { period = period, cell = 1f },
            DitherPattern.Diffusion diffusion => new() { offset = diffusion.Offset },
        };

    private static Fin<PixelFrame> Screen(DitherPattern.Ordered pattern)
        => s_screens.GetValue(pattern, static held => PixelFrame.Row([.. held.Thresholds.ToArray().Cast<float>().Select(Vector4.CreateScalar)], new PixelContent.Values(), held.Thresholds.Width));
}
