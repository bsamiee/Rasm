using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PixelKernels {
    internal static KernelRecord Unpremultiply { get; } = new(ShaderFunction.Unpremultiply);

    internal static KernelRecord Premultiply { get; } = new(ShaderFunction.Premultiply);

    internal static Fin<KernelRecord> Positional(PositionalOperation operation, Picture input)
        => operation switch {
            PositionalOperation.Difference { Gain: DifferenceGain.Scaled scaled } when
                !(scaled.Quantile is >= 0f and <= 1f && scaled.Low <= scaled.High && scaled.Floor is >= 0f and < float.PositiveInfinity) =>
                Fault.Of(ImagingReason.Range, scaled),
            PositionalOperation.Difference difference => KernelRecord.Of(bind => {
                DifferenceAlpha alpha = difference.Alpha.IfNone(DifferenceAlpha.Opaque);
                Difference_parameters parameters = new() {
                    reference = bind(difference.Reference), midpoint = difference.Midpoint,
                    alpha_base = alpha.Base, alpha_limit = alpha.Limit, alpha_slope = alpha.Slope,
                };
                return difference.Gain switch {
                    DifferenceGain.Fixed fixedGain => parameters with { gain = fixedGain.Gain },
                    DifferenceGain.Scaled gain => parameters with {
                        reach = bind(new Picture.Measured(input, new Measurement.Reach(difference.Reference, gain.Quantile, gain.Window, gain.Analysis, gain.Interior))),
                        scaled = 1u,
                        gain = gain.Target,
                        low = gain.Low,
                        high = gain.High,
                        floor = gain.Floor,
                    },
                };
            }),
            PositionalOperation.Contours contours =>
                from levels in Fault.Unless(contours.Step is > 0f and < float.PositiveInfinity && contours.ReferenceLight is > 0f and < float.PositiveInfinity,
                    ImagingReason.Range, (contours.Step, contours.ReferenceLight))
                from hatched in contours.Burn.Traverse(static burn => Hatched(burn.Hatch)).As()
                select KernelRecord.Of(bind => hatched.Fold(new imaging_overlay {
                    field = bind(contours.Light), above = bind(ColorKernels.Lit(contours.Above)), below = bind(ColorKernels.Lit(contours.Below)),
                    measure = imaging_measure.light, light = new Light_weights { rgb = contours.Working.Luminance }, reference = contours.ReferenceLight, spacing = contours.Step,
                    origin_width = contours.ZeroWidth, line_width = contours.LineWidth,
                    above_opacity = contours.LineOpacity * contours.Above.Linear.W, below_opacity = contours.LineOpacity * contours.Below.Linear.W,
                    kept_from = float.PositiveInfinity, saturation = contours.Saturation, dim = contours.Dim, hatched_from = contours.Burn.Map(static burn => burn.Stops).IfNone(float.PositiveInfinity),
                }, (overlay, hatch) => hatch(bind, overlay))).Called(ShaderFunction.ImagingOverlaid),
            PositionalOperation.Isolation isolation =>
                from hatched in isolation.Hatch.Traverse(static held => Hatched(held)).As()
                select KernelRecord.Of(bind => hatched.Fold(
                    new imaging_overlay {
                        field = bind(isolation.Mask), below = bind(ColorKernels.Lit(isolation.Outline)), measure = imaging_measure.red, light = new Light_weights { rgb = isolation.Working.Luminance },
                        origin = (float)isolation.Boundary, origin_width = isolation.LineWidth, below_opacity = isolation.OutlineOpacity * isolation.Outline.Linear.W,
                        kept_from = (float)isolation.Boundary, saturation = isolation.Saturation, dim = isolation.Dim, hatched_from = (float)isolation.Boundary,
                    },
                    (overlay, hatch) => hatch(bind, overlay))).Called(ShaderFunction.ImagingOverlaid),
            PositionalOperation.Pull pull => pull.Field switch {
                PullField.Illumination illumination => KernelRecord.Of(bind => new Lens_vignette {
                    color = bind(ColorKernels.Lit(pull.Color)), lens = new Lens { projection = illumination.Lens.Parameters() },
                    opacity = pull.Color.Linear.W, strength = illumination.Reach, highlights = pull.Highlights,
                }),
                PullField.Coverage coverage =>
                    DistanceProgram.Encode(coverage.Field, Matrix3x2.Identity, program => KernelRecord.Of(bind => new Shape_vignette {
                        color = bind(ColorKernels.Lit(pull.Color)), program = program, opacity = pull.Color.Linear.W, falloff = coverage.Band, highlights = pull.Highlights,
                    })),
            },
            PositionalOperation.Matte matte => KernelRecord.Of(bind => new Matte_parameters { table = bind(matte.Table) }),
            PositionalOperation.ChromaKey key => KernelRecord.Of(new Chroma_key {
                screen = key.Screen.Linear.AsVector3(), strength = key.Screen.Linear.W, width = key.Width, softness = key.Softness,
                chroma_onset = key.Chroma.Low, chroma_full = key.Chroma.High, spill = key.Spill, spill_width = key.SpillWidth, spill_softness = key.SpillSoftness,
                luminance = key.Working.Luminance,
            }),
            PositionalOperation.ThresholdMatte matte => KernelRecord.Of(new Threshold_matte {
                foreground = matte.Foreground, background = matte.Background, threshold = matte.Threshold, softness = matte.Softness, luminance = matte.Working.Luminance,
            }),
            PositionalOperation.ColorFill fill => KernelRecord.Of(new Color_fill { color = fill.Color, blending = fill.Space.Parameters(fill.Mode), seed = fill.Seed }),
            PositionalOperation.WorldPosition world => KernelRecord.Of(new World_position_parameters { camera = world.Camera.Parameters(), axes = world.Axes }),
            PositionalOperation.PictureGrain grain => Films.Grained(grain),
            PositionalOperation.BrightPass bright => KernelRecord.Of(bright.Parameters()),
            PositionalOperation.PictureDamage damage => Films.Damaged(damage),
            PositionalOperation.FlickerGain flicker => KernelRecord.Of(bind => new Flicker_gain { stops = bind(flicker.Stops) }),
            PositionalOperation.Channels channels => KernelRecord.Of(bind => new Channels_parameters {
                source = bind(channels.Source), red = channels.Red.Code(), green = channels.Green.Code(), blue = channels.Blue.Code(), alpha = channels.Alpha.Code(),
            }),
            PositionalOperation.Opaque => new KernelRecord(ShaderFunction.Opaque),
            PositionalOperation.Unpremultiply => Unpremultiply,
            PositionalOperation.Premultiply => Premultiply,
            PositionalOperation.EdgeSource edge => KernelRecord.Of(new imaging_edge_source {
                measure = edge.Channel.Measure, light = edge.Channel == EdgeChannel.Luma ? new Light_weights { rgb = edge.Working.Luminance } : default,
            }),
            PositionalOperation.BokehDepth depth => KernelRecord.Of(bind => new Defocus_radius {
                scale = depth.Scale.Parameters(plane => bind(plane)), limit = (float)depth.Cap,
                lens = new Lens { projection = depth.Lens.Parameters(), focus = depth.Focus.On(depth.Lens).Parameters() },
                zone = new Vector2((float)depth.Zone.Before.Meters, (float)depth.Zone.Behind.Meters), strength = depth.Strength,
            }),
            PositionalOperation.Reciprocal => new KernelRecord(ShaderFunction.Reciprocal),
        };

    internal static metal_scatter_parameters Scattering(PointScatter scatter, Func<Picture, metal_table_texture> bind)
        => scatter.Parameters(bind);

    private static Fin<Func<Func<KernelSource, metal_table_texture>, imaging_overlay, imaging_overlay>> Hatched(OverlayHatch hatch)
        => Fault.Unless(hatch.Pitch is >= 0f and < float.PositiveInfinity && hatch.FilterWidth is >= 0f and < float.PositiveInfinity
                && double.IsFinite((double)hatch.Normal.Radians), ImagingReason.Range, (hatch.Pitch, hatch.FilterWidth, hatch.Normal))
            .Map(Func<Func<KernelSource, metal_table_texture>, imaging_overlay, imaging_overlay> (_) => (bind, overlay) => hatch.Pitch is 0f ? overlay : overlay with {
                hatch = bind(ColorKernels.Lit(hatch.Color)),
                hatch_opacity = hatch.Opacity * hatch.Color.Linear.W,
                hatch_phase = (float)hatch.Phase,
                hatch_duty = (float)hatch.Duty,
                hatch_filter = hatch.FilterWidth,
                hatch_wave = new Vector2((float)double.Cos((double)hatch.Normal.Radians), (float)double.Sin((double)hatch.Normal.Radians)) * (float.Sqrt(2f) / hatch.Pitch),
            });
}
