using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using MetalPerformanceShaders;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QuantizationKernels {
    private static readonly ConditionalWeakTable<DitherPattern.Ordered, Fin<Picture>> s_screens = [];

    // --- [STEPS]

    internal static ColorStep Uniform(QuantizationScheme.Uniform uniform) {
        imaging_quantized rounding = Rounding(uniform);
        return ColorStep.Of(imaging_color_step_code.quantized, bind => rounding with {
            dither = rounding.dither with {
                thresholds = uniform.Amount is 0f ? default : uniform.Pattern switch {
                    DitherPattern.Ordered ordered => bind(Screen(ordered).ThrowIfFail()),
                    DitherPattern.Noise { Values: var values } => values.Map(mask => bind(new Picture.Retained(mask))).IfNone(default(shading_texture_table)),
                    DitherPattern.Diffusion => default,
                },
            },
        });
    }

    // --- [PASSES]

    internal static IO<Unit> Rounded(CommandScope scope, QuantizationScheme scheme, MPSImage input, MPSImage destination)
        => (from size in IO.lift(input.Dimensions)
            from entries in scheme is QuantizationScheme.Palettized { Colors: var colors }
                ? colors.Match(Left: clustering => Statistics.Reduced(scope, input, size, clustering), Right: scope.Image).Map(Some) : IO.pure(Option<MPSImage>.None)
            from held in IO.lift(Fault.Unless(entries.ForAll(static colors => (long)colors.Width * (long)colors.Height <= (long)imaging_dither_palette_limit.entries), ImagingReason.Range, scheme))
            from operation in IO.lift(Stated(scheme, input, entries.Map(static colors => colors.Texture)))
            from rounded in scope.Record(operation, size, destination)
            select unit).Bracket();

    internal static Fin<EffectReach> Reach(QuantizationScheme scheme)
        => scheme is QuantizationScheme.Uniform { Pattern: DitherPattern.Diffusion } or QuantizationScheme.Palettized { Colors.IsRight: true, Pattern: DitherPattern.Diffusion }
            ? Stated(scheme, new Picture.Frame(), new Picture.Frame()).Bind(operation => operation.Reach(PixelExtent.Reference, scheme.GetType()))
            : Fault.Of(ImagingReason.Unsupported, scheme.GetType());

    private static Fin<PlannedOperation> Stated(QuantizationScheme scheme, PlannedSource input, PlannedSource entries) {
        return scheme switch {
            QuantizationScheme.Uniform uniform => Passed(Rounding(uniform), uniform.Pattern),
            QuantizationScheme.Palettized palette => Passed(new imaging_quantized { max_code = 1f, amount = palette.Strength }, palette.Strength is 0f ? Dither.Off : palette.Pattern),
            QuantizationScheme.Jpeg => Fault.Of(ImagingReason.Unsupported, scheme.GetType()),
        };

        Fin<PlannedOperation> Passed(imaging_quantized rounding, DitherPattern pattern)
            => (pattern switch {
                DitherPattern.Ordered ordered => Screen(ordered).Map(Some),
                DitherPattern.Noise { Values: var values } => values,
                DitherPattern.Diffusion => Option<Picture>.None,
            }).Map(thresholds => PlannedOperation.Of(nameof(Planners.imaging_dither_plan), new imaging_dither {
                rounding = scheme is QuantizationScheme.Palettized palette ? rounding with { dither = Thresholds(pattern, palette.Period, palette.First) } : rounding,
                errors = pattern is DitherPattern.Diffusion { Errors: var errors } ? errors.Parameters() : default,
            }, imaging_dither_role.picture, [
                (imaging_dither_role.scene, input), (imaging_dither_role.palette, scheme is QuantizationScheme.Palettized ? entries : new PlannedSource(Option<Picture>.None)), (imaging_dither_role.thresholds, thresholds),
            ]));
    }

    // --- [RECORDS]

    private static imaging_quantized Rounding(QuantizationScheme.Uniform uniform)
        => new() {
            max_code = uniform.Levels.MaxCode, amount = uniform.Amount, evenness = uniform.Evenness, kept_hue = uniform.PreserveHue, curve = uniform.Encoding.Parameters(Gamut.Rec2020),
            dither = Thresholds(uniform.Pattern, uniform.Period, uniform.First) with { cell = uniform.Cell },
        };

    private static imaging_dither_thresholds Thresholds(DitherPattern pattern, uint period, Point first)
        => (pattern switch {
            DitherPattern.Ordered => new imaging_dither_thresholds { source = imaging_threshold.screen },
            DitherPattern.Noise { Tile: var tile } => tile.Map(static held => new imaging_dither_thresholds { source = imaging_threshold.masks, frames = (uint)held.Mask.Frames })
                .IfNone(new imaging_dither_thresholds { source = imaging_threshold.white }),
            DitherPattern.Diffusion => default,
        }) with { period = period, cell = 1f, origin = first.Parameters() };

    private static Fin<Picture> Screen(DitherPattern.Ordered pattern)
        => s_screens.GetValue(pattern, static held => Picture.Table(System.Array.ConvertAll([.. held.Thresholds.Span], Vector4.CreateScalar), held.Thresholds.Width));
}
