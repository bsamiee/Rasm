using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PixelKernels {
    internal static KernelRecord Unpremultiply { get; } = new(ShaderFunction.ImagingUnpremultiplied);

    internal static KernelRecord Premultiply { get; } = new(ShaderFunction.ImagingPremultiplied);

    internal static Fin<KernelRecord> Positional(PositionalOperation operation, Picture input)
        => operation switch {
            PositionalOperation.Difference { Gain: var gain } when !(gain.Low <= gain.High && gain.Floor is >= 0f and < float.PositiveInfinity) => Fault.Of(ImagingReason.Range, gain),
            PositionalOperation.Difference { Gain: var gain } difference => KernelRecord.Of(bind => {
                imaging_difference_settings parameters = new() {
                    reference = bind(difference.From.Reference), midpoint = difference.Midpoint, gain = gain.Low,
                    alpha_base = difference.Alpha.Base, alpha_limit = difference.Alpha.Limit, alpha_slope = difference.Alpha.Slope,
                };
                return gain.Low == gain.High ? parameters : parameters with {
                    reach = bind(difference.From.Of(input)),
                    scaled = 1u,
                    gain = gain.Target,
                    low = gain.Low,
                    high = gain.High,
                    floor = gain.Floor,
                };
            }).Called(ShaderFunction.ImagingDifferenceShown),
            PositionalOperation.Overlay overlay =>
                from levels in Fault.Unless(overlay.Spacing is >= 0f and < float.PositiveInfinity && overlay.Reference.ForAll(static light => light is > 0f and < float.PositiveInfinity),
                    ImagingReason.Range, (overlay.Spacing, overlay.Reference))
                from hatch in overlay.Hatch.Filter(static held => held.Pitch is not 0f).Traverse(static held => Fault.Unless(held.Pitch is > 0f and < float.PositiveInfinity
                    && held.FilterWidth is >= 0f and < float.PositiveInfinity && double.IsFinite((double)held.Normal.Radians), ImagingReason.Range, held).Map(_ => held)).As()
                select KernelRecord.Of(bind => {
                    SignalLight above = overlay.Above.IfNone(overlay.Line);
                    imaging_overlay drawn = new() {
                        field = bind(overlay.Field), above = bind(ColorKernels.Lit(above)), below = bind(ColorKernels.Lit(overlay.Line)),
                        measure = overlay.Of, light = overlay.Working.Weights, reference = overlay.Reference.IfNone(0f),
                        origin = overlay.Origin, spacing = overlay.Spacing, origin_width = overlay.OriginWidth, line_width = overlay.LineWidth,
                        above_opacity = overlay.LineOpacity * above.Linear.W, below_opacity = overlay.LineOpacity * overlay.Line.Linear.W,
                        kept_from = overlay.KeptFrom, saturation = overlay.Saturation, dim = overlay.Dim, hatched_from = float.PositiveInfinity,
                    };
                    return hatch.Fold(drawn, (held, stripes) => held with {
                        hatch = bind(ColorKernels.Lit(stripes.Color)),
                        hatched_from = stripes.From,
                        hatch_opacity = stripes.Opacity * stripes.Color.Linear.W,
                        hatch_phase = (float)stripes.Phase,
                        hatch_duty = (float)stripes.Duty,
                        hatch_filter = stripes.FilterWidth,
                        hatch_wave = new Vector2((float)double.Cos((double)stripes.Normal.Radians), (float)double.Sin((double)stripes.Normal.Radians)) * (float.Sqrt(2f) / stripes.Pitch),
                    });
                }).Called(ShaderFunction.ImagingOverlaid),
            PositionalOperation.Pull pull => pull.Field switch {
                PullField.Illumination illumination => KernelRecord.Of(bind => new imaging_vignette {
                    color = bind(ColorKernels.Lit(pull.Color)), lens = new() { projection = illumination.Lens.Parameters() },
                    opacity = pull.Color.Linear.W, strength = illumination.Reach, highlights = pull.Highlights,
                }),
                PullField.Coverage coverage =>
                    KernelRecord.Shaped(coverage.Field, Matrix3x2.Identity, program => KernelRecord.Of(bind => new imaging_vignette {
                        color = bind(ColorKernels.Lit(pull.Color)), shape = program, opacity = pull.Color.Linear.W, falloff = coverage.Band, highlights = pull.Highlights,
                    })),
            },
            PositionalOperation.Matte matte => KernelRecord.Of(bind => new imaging_matte { table = bind(matte.Table) }),
            PositionalOperation.ChromaKey key => Fault.Unless(
                    (key.Plate.IsSome || !key.Backings.IsEmpty) && key.Backings.Count <= (int)imaging_screen_key_limit.backings
                    && key.Balance is >= 0f and <= 1f && key.Spill is >= 0f and <= 1f && key.Bounds.Low >= 0f && key.Bounds.Low <= key.Bounds.High && key.Bounds.High <= 1f,
                    ImagingReason.Range, key)
                .Map(_ => KernelRecord.Of(bind => {
                    return new imaging_screen_key {
                        plate = Held(key.Plate), ground = Held(key.Ground), core = Held(key.Core), holdout = Held(key.Holdout),
                        backings = key.Backings.ToArray(), count = (uint)key.Backings.Count, light = key.Light,
                        balance = key.Balance, subject = key.Bounds.Low, backing = key.Bounds.High, spill = key.Spill,
                    };

                    shading_texture_table Held(Option<Picture> picture) => picture.Map(held => bind(held)).IfNone(default(shading_texture_table));
                })),
            PositionalOperation.ThresholdMatte matte => KernelRecord.Of(new imaging_threshold_matte {
                foreground = matte.Foreground, background = matte.Background, threshold = matte.Threshold, softness = matte.Softness, luminance = matte.Working.Luminance,
            }),
            PositionalOperation.ColorFill fill => KernelRecord.Of(new imaging_color_fill { color = fill.Color, blending = fill.Space.Parameters(fill.Mode), seed = fill.Seed }),
            PositionalOperation.WorldPosition world => KernelRecord.Of(new imaging_world_position { camera = world.Camera.Parameters(), axes = world.Axes }),
            PositionalOperation.PictureGrain grain => Films.Grained(grain),
            PositionalOperation.Channels channels => KernelRecord.Of(bind => new imaging_channels {
                source = bind(channels.Source), red = channels.Red.Code(), green = channels.Green.Code(), blue = channels.Blue.Code(), alpha = channels.Alpha.Code(),
            }),
            PositionalOperation.AlphaConversion { Convention: var held } => held.Map(straight: Unpremultiply, associated: Premultiply, opaque: new KernelRecord(ShaderFunction.ImagingOpaque)),
            PositionalOperation.EdgeSource edge => KernelRecord.Of(new imaging_edge_source {
                measure = edge.Channel.Measure, light = edge.Channel == EdgeChannel.Luma ? edge.Working.Weights : default,
            }),
            PositionalOperation.Reciprocal => new KernelRecord(ShaderFunction.ImagingReciprocal),
        };
}
