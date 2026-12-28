using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QuantizationKernels {
    private const long SamplesPerColor = 64;

    private static readonly ConditionalWeakTable<DitherPattern.Ordered, Fin<PixelFrame>> s_screens = [];

    // --- [STEPS]

    internal static KernelRecord Uniform(QuantizationScheme.Uniform uniform)
        => KernelRecord.Of(bind => Rounding(uniform) with {
            dither = Thresholds(uniform.Pattern, uniform.Period, uniform.First) with {
                cell = uniform.Cell,
                thresholds = uniform.Amount is 0f ? default : uniform.Pattern switch {
                    DitherPattern.Ordered ordered => bind(Screen(ordered)),
                    DitherPattern.Noise { Values: var values } => values.Map(mask => bind(new Picture.Retained(mask))).IfNone(default(metal_table_texture)),
                    DitherPattern.Diffusion => default,
                },
            },
        }).Called(ShaderFunction.ImagingQuantized);

    // --- [PASSES]

    internal static IO<Unit> Diffused(CommandScope scope, QuantizationScheme.Uniform uniform, MPSImage input, MPSImage destination)
        => Planned(scope, Rounding(uniform), uniform.Pattern, input, None, destination);

    internal static IO<Unit> Painted(CommandScope scope, QuantizationScheme.Palettized palette, MPSImage input, MPSImage destination) {
        DitherPattern pattern = palette.Strength is 0f ? Dither.Off : palette.Pattern;
        return (from entries in palette.Colors.Match(Left: count => Reduced(scope, input, count), Right: lights => scope.Image(lights))
                let colors = (long)entries.Width * (long)entries.Height
                from held in IO.lift(Fault.Unless(colors <= (long)(pattern is DitherPattern.Diffusion ? Palette_limit.cached : Palette_limit.entries), ImagingReason.Range, colors))
                from written in Planned(scope, Rounding(palette, pattern), pattern, input, Some(entries), destination)
                select written).Bracket();
    }

    private static unsafe IO<MPSImage> Reduced(CommandScope scope, MPSImage input, int count)
        => from extent in input.Colored
           from strip in IO.lift(PixelExtent.Validated(count, 1))
           from entries in scope.Scratch(strip)
           from found in scope.Record(nameof(Planners.imaging_measurement_plan), pins => new imaging_measurement {
               rows = pins.Of<Imaging_measured>(new[] { Statistics.Colors(Statistics.Whole(extent), None, stored: true) with { coverage = 1u } }), row_count = 1,
               palette = pins.Of<imaging_palette>(new[] {
                   new imaging_palette { count = (uint)count, turns = 20u, samples = uint.CreateSaturating(count * SamplesPerColor) },
               }),
           }, (imaging_measurement_role.entries, entries), [(imaging_measurement_role.picture, input)], size: extent)
           select (MPSImage)entries;

    private static IO<Unit> Planned(CommandScope scope, Quantized rounding, DitherPattern pattern, MPSImage input, Option<MPSImage> palette, MPSImage destination)
        => from thresholds in Supplied(scope, pattern)
           from rounded in scope.Record(nameof(Planners.imaging_dither_plan), _ => Stated(rounding, pattern), (imaging_dither_role.picture, destination), [
               (imaging_dither_role.scene, input), (imaging_dither_role.palette, palette), (imaging_dither_role.thresholds, thresholds),
           ])
           select rounded;

    private static IO<PlannedSource> Supplied(CommandScope scope, DitherPattern pattern)
        => pattern switch {
            DitherPattern.Ordered ordered => IO.lift(Screen(ordered)).Bind(scope.Table).Map(static screen => new PlannedSource(screen)),
            DitherPattern.Noise { Values: var values } => IO.pure(new PlannedSource(values)),
            DitherPattern.Diffusion => IO.pure(new PlannedSource(Option<Picture>.None)),
        };

    // --- [REACH]

    [Description("How far a scheme that passes errors on reads around a pixel. One that takes its colors from the picture reads all of it")]
    internal static Fin<EffectReach> Reach(QuantizationScheme scheme)
        => scheme switch {
            QuantizationScheme.Uniform { Pattern: DitherPattern.Diffusion } uniform => Planned(Rounding(uniform), uniform.Pattern, imaging_dither_role.scene),
            QuantizationScheme.Palettized { Colors.IsRight: true, Pattern: DitherPattern.Diffusion } palette
                => Planned(Rounding(palette, palette.Pattern), palette.Pattern, imaging_dither_role.scene, imaging_dither_role.palette),
            QuantizationScheme.Uniform or QuantizationScheme.Palettized or QuantizationScheme.Jpeg => Fault.Of(ImagingReason.Unsupported, scheme.GetType()),
        };

    private static unsafe Fin<EffectReach> Planned(Quantized rounding, DitherPattern pattern, params Seq<imaging_dither_role> filled)
        => new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_dither_plan)), pins => (nint)pins.Of<imaging_dither>(new[] { Stated(rounding, pattern) }), PixelExtent.Reference,
            filled.Map(static role => new PlannedResource((uint)role, None, Filled: true)).Strict()) { Wanted = 1UL << (int)imaging_dither_role.picture }.Reach(pattern.GetType());

    // --- [RECORDS]

    private static imaging_dither Stated(Quantized rounding, DitherPattern pattern)
        => new() { rounding = rounding, errors = pattern is DitherPattern.Diffusion { Errors: var errors } ? errors.Parameters() : default };

    private static Quantized Rounding(QuantizationScheme.Uniform uniform)
        => new() {
            max_code = uniform.Levels.MaxCode, amount = uniform.Amount, evenness = uniform.Evenness, kept_hue = uniform.PreserveHue, curve = uniform.Encoding.Parameters(Gamut.Rec2020),
            dither = Thresholds(uniform.Pattern, uniform.Period, uniform.First),
        };

    private static Quantized Rounding(QuantizationScheme.Palettized palette, DitherPattern pattern)
        => new() { max_code = 1f, amount = palette.Strength, dither = Thresholds(pattern, palette.Period, palette.First) };

    private static Dither_parameters Thresholds(DitherPattern pattern, uint period, Point first)
        => (pattern switch {
            DitherPattern.Ordered => new Dither_parameters { source = Threshold_code.screen },
            DitherPattern.Noise { Tile: var tile } => tile.Map(static held => new Dither_parameters { source = Threshold_code.masks, frames = (uint)held.Mask.Frames })
                .IfNone(new Dither_parameters { source = Threshold_code.white }),
            DitherPattern.Diffusion => default,
        }) with { period = period, cell = 1f, first_column = first.X, first_row = first.Y };

    private static Fin<PixelFrame> Screen(DitherPattern.Ordered pattern)
        => s_screens.GetValue(pattern, static held => PixelFrame.Row([.. held.Thresholds.ToArray().Cast<float>().Select(Vector4.CreateScalar)], new PixelContent.Values(), held.Thresholds.Width));
}
