using System.Drawing;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PixelKernels {
    // --- [ALPHA]

    internal static KernelDispatch Unpremultiply { get; } = Parameters.NoArguments.Called(new PositionalOperation.Unpremultiply());

    internal static KernelDispatch Premultiply { get; } = Parameters.NoArguments.Called(new PositionalOperation.Premultiply());

    // --- [POSITIONAL]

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
                from hatch in Hatching(contours.Hatch, contours.HatchPitch)
                select Parameters.Of(bind => new Contours_parameters {
                    light = bind(contours.Light), above = bind(ColorKernels.Lit(contours.Above)), below = bind(ColorKernels.Lit(contours.Below)), burn = bind(ColorKernels.Lit(contours.Burn)),
                    luminance = contours.Working.Luminance, step = contours.Step, burn_stops = contours.BurnStops.IfNone(float.PositiveInfinity),
                    saturation = contours.Saturation, dim = contours.Dim, line_width = contours.LineWidth, zero_width = contours.ZeroWidth,
                    line_opacity = contours.LineOpacity * new Vector2(contours.Above.Linear.W, contours.Below.Linear.W),
                    hatch_pitch = contours.HatchPitch, burn_opacity = contours.BurnOpacity * contours.Burn.Linear.W,
                    hatch_geometry = hatch, reference_light = contours.ReferenceLight,
                }).Called(contours),
            PositionalOperation.Isolation isolation =>
                from hatch in isolation.Hatch.Traverse(held => Hatching(held.Geometry, held.Pitch).Map(geometry => (Style: held, Geometry: geometry))).As()
                select Parameters.Of(bind => hatch.Fold(
                    new Isolation_parameters {
                        mask = bind(isolation.Mask), outline = bind(ColorKernels.Lit(isolation.Outline)), luminance = isolation.Working.Luminance,
                        saturation = isolation.Saturation, dim = isolation.Dim, line_width = isolation.LineWidth,
                        outline_opacity = isolation.OutlineOpacity * isolation.Outline.Linear.W, boundary = (float)isolation.Boundary,
                    },
                    (parameters, pattern) => parameters with {
                        hatch = bind(ColorKernels.Lit(pattern.Style.Color)),
                        hatch_pitch = pattern.Style.Pitch,
                        hatch_opacity = pattern.Style.Opacity * pattern.Style.Color.Linear.W,
                        hatch_geometry = pattern.Geometry,
                    })).Called(isolation),
            PositionalOperation.Pull pull => pull.Field switch {
                PullField.Illumination illumination => Parameters.Of(bind => new Pull_illumination_parameters {
                    color = bind(ColorKernels.Lit(pull.Color)), lens = illumination.Lens.Parameters(), alpha = pull.Color.Linear.W, reach = illumination.Reach, highlights = pull.Highlights,
                }).Called(pull, illumination),
                PullField.Coverage coverage =>
                    from encoded in DistanceProgram.Encode(coverage.Field, Matrix3x2.Identity, program => Parameters.Of(bind => new Pull_coverage_parameters {
                        color = bind(ColorKernels.Lit(pull.Color)), program = program, alpha = pull.Color.Linear.W, band = coverage.Band, highlights = pull.Highlights,
                    }))
                    select encoded.Record.Called(pull, coverage, encoded.Instructions),
            },
            PositionalOperation.Matte matte => Parameters.Of(bind => new Matte_parameters { table = bind(matte.Table) }).Called(matte),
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
                    })).Called(noise),
            PositionalOperation.Grain grain => Parameters.Of(bind => new Grain_parameters {
                draws = grain.Draws.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), sizes = grain.Sizes, seed = grain.Seed.Parameters(),
                mix = grain.Mix, luminance = grain.Working.Luminance, shadows = grain.Weights.Shadows, midtones = grain.Weights.Midtones,
                highlights = grain.Weights.Highlights, slopes = grain.Slopes, onset = grain.Onset,
                window = NoiseWindow(grain.Window),
            }).Called(grain),
            PositionalOperation.BrightPass bright => Parameters.Of(bright.Parameters()).Called(bright),
            PositionalOperation.DamageMarks damage => Parameters.Of(bind => {
                metal_table_texture Plane(PixelPass plane) => bind(plane);
                return damage.Parameters(Spotted(damage.Specks, Plane), Spotted(damage.Dirt, Plane), Spotted(damage.Blotches, Plane),
                    damage.Window.Map(static window => new Vector4(window.Origin.X, window.Origin.Y, window.Extent.Width, window.Extent.Height)).IfNone(Vector4.Zero));
            }).Called(damage),
            PositionalOperation.FlickerGain flicker => Parameters.Of(new Flicker_gain {
                depth = flicker.Depth, position = flicker.Position, octaves = flicker.Flutter.Parameters(), seed = flicker.Seed.Parameters(),
            }).Called(flicker),
            PositionalOperation.VideoNoise tape => Parameters.Of(new Video_noise_parameters {
                level = new Vector2(tape.Luma, tape.Chroma), length = tape.Length, link = tape.Link, lines = tape.Lines, seed = tape.Seed.Parameters(),
            }).Called(tape),
            PositionalOperation.Raster raster => Parameters.Of(raster.Parameters(raster.Interlaced.Flag)).Called(raster),
            PositionalOperation.Snow snow => Parameters.Of(bind => snow.Parameters(snow.Density.Parameters(plane => bind(plane)))).Called(snow),
            PositionalOperation.CrossColor cross => Parameters.Of(bind => new Cross_color_parameters {
                lowpass = bind(cross.Lowpass), subcarrier = (float)cross.Standard.Subcarrier,
                phase = (float)double.Ieee754Remainder(cross.Standard.Cycles * cross.Count * cross.Standard.Lines, 1d),
                advance = (float)double.Ieee754Remainder(cross.Standard.Cycles, 1d),
                lines = cross.Lines, alternates = cross.Standard.Alternates.Flag, odd = long.IsOddInteger(cross.Count * cross.Standard.Lines).Flag, amount = cross.Amount,
            }).Called(cross),
            PositionalOperation.Channels channels => Parameters.Of(bind => new Channels_parameters {
                source = bind(channels.Source), red = channels.Red.Code(), green = channels.Green.Code(), blue = channels.Blue.Code(), alpha = channels.Alpha.Code(),
            }).Called(channels),
            PositionalOperation.Opaque opaque => Parameters.NoArguments.Called(opaque),
            PositionalOperation.Unpremultiply => Unpremultiply,
            PositionalOperation.Premultiply => Premultiply,
            PositionalOperation.EdgeSource edge => (edge.Source is EdgeSource.Luma luma
                    ? Parameters.Of(new Edge_source_luma_parameters { luminance = luma.Working.Luminance }) : Parameters.NoArguments)
                .Called(edge, edge.Source),
            PositionalOperation.BokehDepth depth => Parameters.Of(bind => {
                float focus = (float)depth.FocusDistance;
                return new Bokeh_depth_parameters {
                    focus_distance = focus, focus_distance_residual = (float)(depth.FocusDistance - focus),
                    radius_scale = depth.Scale.Parameters(plane => bind(plane)), cap = (float)depth.Cap,
                };
            }).Called(depth),
            PositionalOperation.Reciprocal reciprocal => Parameters.NoArguments.Called(reciprocal),
        };

    // --- [COMPOSITING]

    internal static KernelDispatch Composited(PixelPass.Composited composited)
        => Parameters.Of(new Composited_parameters {
            mode = composited.Mode.Code(), opacity = composited.Opacity, alpha = composited.Alpha.Code(), masks = (uint)composited.Masks.Count,
        }).Record(composited.Masks.Map(static mask => Parameters.Of(bind => (mask.Key switch {
            MaskKey.Alpha => new Mask_parameters { key = Mask_key_code.alpha },
            MaskKey.Lightness lightness => new Mask_parameters { key = Mask_key_code.lightness, luminance = lightness.Working.Luminance },
            MaskKey.Luminance luminance => new Mask_parameters {
                key = Mask_key_code.luminance, luminance = luminance.Working.Luminance, levels = new Vector2(luminance.Levels.Low, luminance.Levels.High),
            },
            MaskKey.Clipping clipping => new Mask_parameters { key = Mask_key_code.clipping, levels = new Vector2(clipping.Levels.Low, clipping.Levels.High) },
        }) with {
            operation = mask.Operation.Map(add: Mask_operation_code.add, subtract: Mask_operation_code.subtract, multiply: Mask_operation_code.multiply),
            inverted = mask.Inverted.Flag,
            matte = mask.Matte.Map(matte => bind(matte)).IfNone(default(metal_table_texture)),
        }))).Called(composited, taps: 1L + composited.Masks.Count);

    private static metal_noise_window NoiseWindow(Option<(PixelExtent Extent, Point Origin)> window)
        => window.Map(static region => new metal_noise_window {
            start = new Vector2(region.Origin.X - region.Extent.Width * 0.5f, region.Origin.Y - region.Extent.Height * 0.5f),
            short_side = region.Extent.ShortSide,
        }).IfNone(default(metal_noise_window));

    private static Spot_parameters Spotted(SpotMarks spots, Func<PixelPass, metal_table_texture> bind)
        => new() { elements = Scattering(spots.Elements, bind), mark = spots.Mark.Parameters(), softness = spots.Softness };

    // --- [VARIATION]

    internal static metal_scatter_parameters Scattering(PointScatter scatter, Func<PixelPass, metal_table_texture> bind)
        => scatter.Parameters(scatter.Density.Parameters(bind), scatter.Size.Parameters(bind), scatter.Gain.Parameters(bind), scatter.Flying.Flag);

    private static Fin<Hatch_geometry> Hatching(HatchGeometry geometry, float pitch)
        => Fault.Unless(pitch is >= 0f and < float.PositiveInfinity && geometry.FilterWidth is >= 0f and < float.PositiveInfinity
                && double.IsFinite((double)geometry.Normal.Radians), ImagingReason.Range, (pitch, geometry.FilterWidth, geometry.Normal))
            .Map(_ => new Hatch_geometry {
                turn = (float)double.Ieee754Remainder((double)geometry.Normal.Radians - (double)HatchGeometry.Default.Normal.Radians, double.Tau),
                duty = (float)geometry.Duty, phase = (float)geometry.Phase, filter_width = geometry.FilterWidth,
            });
}
