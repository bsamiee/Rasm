using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PixelKernels {
    internal static KernelDispatch Unpremultiply { get; } = Parameters.NoArguments.Called(new PositionalOperation.Unpremultiply());

    internal static KernelDispatch Premultiply { get; } = Parameters.NoArguments.Called(new PositionalOperation.Premultiply());

    internal static Fin<KernelDispatch> Positional(PositionalOperation operation, Picture input)
        => operation switch {
            PositionalOperation.Difference { Gain: DifferenceGain.Scaled scaled } when
                !(scaled.Quantile is >= 0f and <= 1f && scaled.Low <= scaled.High && scaled.Floor is >= 0f and < float.PositiveInfinity) =>
                Fault.Of(ImagingReason.Range, scaled),
            PositionalOperation.Difference difference => Parameters.Of(bind => {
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
            }).Called(difference),
            PositionalOperation.Contours contours =>
                from levels in Fault.Unless(contours.Step is > 0f and < float.PositiveInfinity && contours.ReferenceLight is > 0f and < float.PositiveInfinity,
                    ImagingReason.Range, (contours.Step, contours.ReferenceLight))
                from hatched in contours.Burn.Traverse(static burn => Hatched(burn.Hatch)).As()
                select Parameters.Of(bind => hatched.Fold(new imaging_overlay {
                    field = bind(contours.Light), above = bind(ColorKernels.Lit(contours.Above)), below = bind(ColorKernels.Lit(contours.Below)),
                    measure = imaging_measure.light, light = new Light_weights { rgb = contours.Working.Luminance }, reference = contours.ReferenceLight, spacing = contours.Step,
                    origin_width = contours.ZeroWidth, line_width = contours.LineWidth,
                    above_opacity = contours.LineOpacity * contours.Above.Linear.W, below_opacity = contours.LineOpacity * contours.Below.Linear.W,
                    kept_from = float.PositiveInfinity, saturation = contours.Saturation, dim = contours.Dim, hatched_from = contours.Burn.Map(static burn => burn.Stops).IfNone(float.PositiveInfinity),
                }, (overlay, hatch) => hatch(bind, overlay))).Called("imaging_overlaid"),
            PositionalOperation.Isolation isolation =>
                from hatched in isolation.Hatch.Traverse(static held => Hatched(held)).As()
                select Parameters.Of(bind => hatched.Fold(
                    new imaging_overlay {
                        field = bind(isolation.Mask), below = bind(ColorKernels.Lit(isolation.Outline)), measure = imaging_measure.red, light = new Light_weights { rgb = isolation.Working.Luminance },
                        origin = (float)isolation.Boundary, origin_width = isolation.LineWidth, below_opacity = isolation.OutlineOpacity * isolation.Outline.Linear.W,
                        kept_from = (float)isolation.Boundary, saturation = isolation.Saturation, dim = isolation.Dim, hatched_from = (float)isolation.Boundary,
                    },
                    (overlay, hatch) => hatch(bind, overlay))).Called("imaging_overlaid"),
            PositionalOperation.Pull pull => pull.Field switch {
                PullField.Illumination illumination => Parameters.Of(bind => new Lens_vignette {
                    color = bind(ColorKernels.Lit(pull.Color)), lens = new Lens { projection = illumination.Lens.Parameters() },
                    opacity = pull.Color.Linear.W, strength = illumination.Reach, highlights = pull.Highlights,
                }).Called(PixelKernel.DefaultEntry<Lens_vignette>()),
                PullField.Coverage coverage =>
                    from encoded in DistanceProgram.Encode(coverage.Field, Matrix3x2.Identity, program => Parameters.Of(bind => new Shape_vignette {
                        color = bind(ColorKernels.Lit(pull.Color)), program = program, opacity = pull.Color.Linear.W, falloff = coverage.Band, highlights = pull.Highlights,
                    }))
                    select encoded.Record.Called(PixelKernel.DefaultEntry<Shape_vignette>(), encoded.Instructions),
            },
            PositionalOperation.Matte matte => Parameters.Of(bind => new Matte_parameters { table = bind(matte.Table) }).Called(matte),
            PositionalOperation.ChromaKey key => Parameters.Of(new Chroma_key {
                screen = key.Screen.Linear.AsVector3(), strength = key.Screen.Linear.W, width = key.Width, softness = key.Softness,
                chroma_onset = key.Chroma.Low, chroma_full = key.Chroma.High, spill = key.Spill, spill_width = key.SpillWidth, spill_softness = key.SpillSoftness,
                luminance = key.Working.Luminance,
            }).Called(key),
            PositionalOperation.ThresholdMatte matte => Parameters.Of(new Threshold_matte {
                foreground = matte.Foreground, background = matte.Background, threshold = matte.Threshold, softness = matte.Softness, luminance = matte.Working.Luminance,
            }).Called(matte),
            PositionalOperation.ColorFill fill => Parameters.Of(new Color_fill { color = fill.Color, blending = fill.Space.Parameters(fill.Mode), seed = fill.Seed }).Called(fill),
            PositionalOperation.WorldPosition world => Parameters.Of(new World_position_parameters { camera = world.Camera.Parameters(), axes = world.Axes }).Called(world),
            PositionalOperation.PhotonNoise noise =>
                from response in Fault.Unless(noise.Response.ForAll(static profile =>
                    Vector4.GreaterThanOrEqualAll(profile.Weights, Vector4.Zero) && Vector4.LessThanOrEqualAll(profile.Weights, Vector4.One) && profile.Weights != Vector4.Zero),
                    ImagingReason.Range, noise.Response)
                select Parameters.Of(bind => noise.Response.Fold(
                    new Photon_noise_parameters {
                        hot = Scattering(noise.Hot, plane => bind(plane)), size = noise.Size, row = noise.Row,
                        shot = noise.Shot, read = noise.Read, mix = noise.Mix, luminance = noise.Working.Luminance, seed = noise.Seed.Parameters(),
                        window = NoiseWindow(noise.Window),
                    },
                    static (parameters, profile) => parameters with {
                        defect_weights = profile.Weights,
                        defect_crosstalk = (float)profile.Crosstalk,
                        defect_softness = (float)profile.Softness,
                    })).Called(noise, taps: 1L + noise.Hot.Cells),
            PositionalOperation.PictureGrain grain => Films.Grained(grain).Called(grain),
            PositionalOperation.BrightPass bright => Parameters.Of(bright.Parameters()).Called(bright),
            PositionalOperation.PictureDamage damage => Films.Worn(damage.Wear).Map(units => Films.Damaged(damage).Called(damage, taps: units)),
            PositionalOperation.FlickerGain flicker => Parameters.Of(bind => new Flicker_gain { stops = bind(flicker.Stops) }).Called(flicker),
            PositionalOperation.Channels channels => Parameters.Of(bind => new Channels_parameters {
                source = bind(channels.Source), red = channels.Red.Code(), green = channels.Green.Code(), blue = channels.Blue.Code(), alpha = channels.Alpha.Code(),
            }).Called(channels),
            PositionalOperation.Opaque opaque => Parameters.NoArguments.Called(opaque),
            PositionalOperation.Unpremultiply => Unpremultiply,
            PositionalOperation.Premultiply => Premultiply,
            PositionalOperation.EdgeSource edge => (edge.Channel == EdgeChannel.Luma
                    ? Parameters.Of(new Edge_source_luma_parameters { luminance = edge.Working.Luminance }) : Parameters.NoArguments)
                .Called($"{PixelKernel.DefaultEntry(edge.GetType())}_{edge.Channel.Key}"),
            PositionalOperation.BokehDepth depth => Parameters.Of(bind => new Defocus_radius {
                scale = depth.Scale.Parameters(plane => bind(plane)), limit = (float)depth.Cap,
                lens = new Lens { projection = depth.Lens.Parameters(), focus = depth.Optics },
                zone = new Vector2((float)depth.Zone.Before.Meters, (float)depth.Zone.Behind.Meters), strength = depth.Strength,
            }).Called(PixelKernel.DefaultEntry<Defocus_radius>()),
            Screening screening => Impressions.Encode(screening),
            PositionalOperation.Reciprocal reciprocal => Parameters.NoArguments.Called(reciprocal),
        };

    internal static int GroundOffset {
        get {
            Layer_parameters record = default;
            return (int)Unsafe.ByteOffset(ref Unsafe.As<Layer_parameters, byte>(ref record), ref Unsafe.As<metal_table_texture, byte>(ref record.ground));
        }
    }

    internal static KernelDispatch Composited(Picture.Composited composited)
        => Parameters.Of(bind => new Layer_parameters {
            transmission = composited.Transmission.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), blending = composited.Space.Parameters(composited.Mode),
            opacity = composited.Opacity, alpha = composited.Alpha.Code(), terms = (uint)composited.Masks.Count, seed = composited.Seed,
        }).Record(composited.Masks.Map(static mask => Parameters.Of(bind => new Selection_term {
            key = mask.Key.Levels.Fold(new Selection_key {
                picture = mask.Matte.Map(matte => bind(matte)).IfNone(default(metal_table_texture)),
                measure = Measured(mask.Key.Measure), answer = Selection_answer.value, axis = mask.Key.Axis, softness = mask.Key.Softness,
            }, (held, levels) => held with {
                answer = mask.Key.Outside ? Selection_answer.outside : Selection_answer.window,
                low = levels.Low,
                high = levels.High,
            }),
            join = mask.Operation.Map(add: Selection_join.add, subtract: Selection_join.subtract, multiply: Selection_join.intersect),
            inverted = mask.Inverted.Flag, share = 1f,
        }))).Called("imaging_layer", 1L + composited.Masks.Count);

    private static Selection_measure Measured(MaskMeasure measure)
        => measure.Map(
            coverage: Selection_measure.coverage, value: Selection_measure.value, level: Selection_measure.level, coveringLevel: Selection_measure.covering_level,
            light: Selection_measure.light, meanLight: Selection_measure.mean_light, peakLight: Selection_measure.peak_light, channels: Selection_measure.channels,
            hue: Selection_measure.hue, saturation: Selection_measure.saturation, colorfulness: Selection_measure.colorfulness,
            relativeColorfulness: Selection_measure.relative_colorfulness, perceivedHue: Selection_measure.perceived_hue, perceivedChroma: Selection_measure.perceived_chroma,
            perceivedLightness: Selection_measure.perceived_lightness, distance: Selection_measure.distance, height: Selection_measure.height, facing: Selection_measure.facing);

    private static metal_noise_window NoiseWindow(Option<(PixelExtent Extent, Point Origin)> window)
        => window.Map(static region => new metal_noise_window {
            start = new Vector2(region.Origin.X - region.Extent.Width * 0.5f, region.Origin.Y - region.Extent.Height * 0.5f),
            short_side = region.Extent.ShortSide,
        }).IfNone(default(metal_noise_window));

    internal static metal_scatter_parameters Scattering(PointScatter scatter, Func<Picture, metal_table_texture> bind)
        => scatter.Parameters(bind);

    private static Fin<Func<Func<TextureBinding, metal_table_texture>, imaging_overlay, imaging_overlay>> Hatched(OverlayHatch hatch)
        => Fault.Unless(hatch.Pitch is >= 0f and < float.PositiveInfinity && hatch.FilterWidth is >= 0f and < float.PositiveInfinity
                && double.IsFinite((double)hatch.Normal.Radians), ImagingReason.Range, (hatch.Pitch, hatch.FilterWidth, hatch.Normal))
            .Map(Func<Func<TextureBinding, metal_table_texture>, imaging_overlay, imaging_overlay> (_) => (bind, overlay) => hatch.Pitch is 0f ? overlay : overlay with {
                hatch = bind(ColorKernels.Lit(hatch.Color)),
                hatch_opacity = hatch.Opacity * hatch.Color.Linear.W,
                hatch_phase = (float)hatch.Phase,
                hatch_duty = (float)hatch.Duty,
                hatch_filter = hatch.FilterWidth,
                hatch_wave = new Vector2((float)double.Cos((double)hatch.Normal.Radians), (float)double.Sin((double)hatch.Normal.Radians)) * (float.Sqrt(2f) / hatch.Pitch),
            });
}
