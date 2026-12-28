using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PixelKernels {
    internal static KernelDispatch Unpremultiply { get; } = Parameters.NoArguments.Called(new PositionalOperation.Unpremultiply());

    internal static KernelDispatch Premultiply { get; } = Parameters.NoArguments.Called(new PositionalOperation.Premultiply());

    internal static Fin<KernelDispatch> Positional(PositionalOperation operation, PixelPass input)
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
                        reach = bind(new PixelPass.Measured(input, new Measurement.Reach(difference.Reference, gain.Quantile, gain.Window, gain.Analysis, gain.Interior))),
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
                from hatched in Hatched(contours.Hatch, contours.HatchPitch, contours.Burn, contours.BurnOpacity)
                select Parameters.Of(bind => hatched(bind, new imaging_overlay {
                    field = bind(contours.Light), above = bind(ColorKernels.Lit(contours.Above)), below = bind(ColorKernels.Lit(contours.Below)),
                    measure = imaging_measure.light, light = new Light_weights { rgb = contours.Working.Luminance }, reference = contours.ReferenceLight, spacing = contours.Step,
                    origin_width = contours.ZeroWidth, line_width = contours.LineWidth,
                    above_opacity = contours.LineOpacity * contours.Above.Linear.W, below_opacity = contours.LineOpacity * contours.Below.Linear.W,
                    kept_from = float.PositiveInfinity, saturation = contours.Saturation, dim = contours.Dim, hatched_from = contours.BurnStops.IfNone(float.PositiveInfinity),
                })).Called("imaging_overlaid"),
            PositionalOperation.Isolation isolation =>
                from hatched in isolation.Hatch.Traverse(static held => Hatched(held.Geometry, held.Pitch, held.Color, held.Opacity)).As()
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
            PositionalOperation.EdgeSource edge => (edge.Source is EdgeSource.Luma luma
                    ? Parameters.Of(new Edge_source_luma_parameters { luminance = luma.Working.Luminance }) : Parameters.NoArguments)
                .Called(edge, edge.Source),
            PositionalOperation.BokehDepth depth => Parameters.Of(bind => new Defocus_radius {
                scale = depth.Scale.Parameters(plane => bind(plane)), limit = (float)depth.Cap,
                lens = new Lens { projection = depth.Lens.Parameters(), focus = depth.Optics },
                zone = new Vector2((float)depth.Zone.Before.Meters, (float)depth.Zone.Behind.Meters), strength = depth.Strength,
            }).Called(PixelKernel.DefaultEntry<Defocus_radius>()),
            PositionalOperation.Halftone halftone =>
                from tables in Impressions.Tables(halftone.Process, halftone.Rounds)
                select Parameters.Of(bind => new Halftone {
                    first = bind(tables.Films[0]), second = tables.Films.At(1).Map(plane => bind(plane)).IfNone(default(metal_table_texture)), inks = bind(tables.Inks), thresholds = bind(tables.Thresholds),
                    corner = halftone.Corner, process = halftone.Process,
                }).Called(halftone, taps: 1L + halftone.Process.count * 8L),
            PositionalOperation.Reciprocal reciprocal => Parameters.NoArguments.Called(reciprocal),
        };

    internal static int GroundOffset {
        get {
            Layer_parameters record = default;
            return (int)Unsafe.ByteOffset(ref Unsafe.As<Layer_parameters, byte>(ref record), ref Unsafe.As<metal_table_texture, byte>(ref record.ground));
        }
    }

    internal static KernelDispatch Composited(PixelPass.Composited composited)
        => Parameters.Of(bind => new Layer_parameters {
            transmission = composited.Transmission.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), blending = composited.Space.Parameters(composited.Mode),
            opacity = composited.Opacity, alpha = composited.Alpha.Code(), terms = (uint)composited.Masks.Count, seed = composited.Seed,
        }).Record(composited.Masks.Map(static mask => Parameters.Of(bind => new Selection_term {
            key = (mask.Key switch {
                MaskKey.Alpha => new Selection_key { measure = Selection_measure.coverage, answer = Selection_answer.value },
                MaskKey.Lightness lightness => new Selection_key {
                    measure = Selection_measure.covering_level, answer = Selection_answer.value, axis = lightness.Working.Luminance,
                },
                MaskKey.Luminance luminance => new Selection_key {
                    measure = Selection_measure.level, low = luminance.Levels.Low, high = luminance.Levels.High, axis = luminance.Working.Luminance,
                },
                MaskKey.Clipping clipping => new Selection_key {
                    measure = Selection_measure.channels, answer = Selection_answer.outside, low = clipping.Levels.Low, high = float.BitDecrement(clipping.Levels.High),
                },
            }) with { picture = mask.Matte.Map(matte => bind(matte)).IfNone(default(metal_table_texture)) },
            join = mask.Operation.Map(add: Selection_join.add, subtract: Selection_join.subtract, multiply: Selection_join.intersect),
            inverted = mask.Inverted.Flag, share = 1f,
        }))).Called("imaging_layer", 1L + composited.Masks.Count);

    private static metal_noise_window NoiseWindow(Option<(PixelExtent Extent, Point Origin)> window)
        => window.Map(static region => new metal_noise_window {
            start = new Vector2(region.Origin.X - region.Extent.Width * 0.5f, region.Origin.Y - region.Extent.Height * 0.5f),
            short_side = region.Extent.ShortSide,
        }).IfNone(default(metal_noise_window));

    internal static metal_scatter_parameters Scattering(PointScatter scatter, Func<PixelPass, metal_table_texture> bind)
        => scatter.Parameters(bind);

    private static Fin<Func<Func<TextureBinding, metal_table_texture>, imaging_overlay, imaging_overlay>> Hatched(HatchGeometry geometry, float pitch, SignalLight ink, float opacity)
        => Fault.Unless(pitch is >= 0f and < float.PositiveInfinity && geometry.FilterWidth is >= 0f and < float.PositiveInfinity
                && double.IsFinite((double)geometry.Normal.Radians), ImagingReason.Range, (pitch, geometry.FilterWidth, geometry.Normal))
            .Map(Func<Func<TextureBinding, metal_table_texture>, imaging_overlay, imaging_overlay> (_) => (bind, overlay) => pitch is 0f ? overlay : overlay with {
                hatch = bind(ColorKernels.Lit(ink)),
                hatch_opacity = opacity * ink.Linear.W,
                hatch_phase = (float)geometry.Phase,
                hatch_duty = (float)geometry.Duty,
                hatch_filter = geometry.FilterWidth,
                hatch_wave = new Vector2((float)double.Cos((double)geometry.Normal.Radians), (float)double.Sin((double)geometry.Normal.Radians)) * (float.Sqrt(2f) / pitch),
            });
}
