using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal.Passes;
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class ShaderCalls {
    private static readonly Func<Type, string> s_names = memoUnsafe<Type, string>(static type => JsonNamingPolicy.SnakeCaseLower.ConvertName(type.Name));
    private static readonly Func<(Type Owner, Type Variant), string> s_variants = memoUnsafe<(Type Owner, Type Variant),
        string>(static pair => $"{s_names(pair.Owner)}_{s_names(pair.Variant)}");

    // --- [ALPHA]

    internal static KernelDispatch Unpremultiply { get; } = Parameters.NoArguments.Called(Named(new PositionalOperation.Unpremultiply()));

    internal static KernelDispatch Premultiply { get; } = Parameters.NoArguments.Called(Named(new PositionalOperation.Premultiply()));

    // --- [COLOR]

    internal static Seq<KernelDispatch> Color(ColorTransform transform, PixelPass input)
        => transform switch {
            ColorTransform.Cube cube => [Parameters.Of(bind => new Cube_parameters {
                interpolation = cube.Interpolation.Code(), size = (uint)cube.Lattice.Size, domain_minimum = cube.Lattice.DomainMinimum, domain_maximum = cube.Lattice.DomainMaximum,
                lattice = bind(cube.Lattice),
            }).Called(Named(cube))],
            ColorTransform.ChannelCurve curve => [Parameters.Of(bind => new Channel_curve_parameters {
                table = bind(curve.Table), domain_minimum = curve.Table.DomainMinimum, domain_maximum = curve.Table.DomainMaximum,
                red = Spanned(curve.Inversion, 0), green = Spanned(curve.Inversion, 1), blue = Spanned(curve.Inversion, 2), length = (uint)curve.Table.Length,
                flags = (curve.Table.HalfDomain ? Channel_curve_flags.channel_curve_flag_half_domain : Channel_curve_flags.channel_curve_flag_none)
                    | (curve.Inversion.IsSome ? Channel_curve_flags.channel_curve_flag_inverted : Channel_curve_flags.channel_curve_flag_none),
                hue_adjust = curve.HueAdjust.Flag,
            }).Called(Named(curve))],
            ColorTransform.Affine affine => [Parameters.Of(ParameterMaps.Map(affine)).Called(Named(affine))],
            ColorTransform.Range range => [Parameters.Of(ParameterMaps.Map(range)).Called(Named(range))],
            ColorTransform.Log log => [Parameters.Of(new Log_parameters { curve = log.Curve.Parameters, inverted = log.Inverted.Flag }).Called(Named(log))],
            ColorTransform.Exponent exponent => [Parameters.Of(new Exponent_parameters {
                mon_curve = exponent.Style.MonCurve.Flag, mirror = exponent.Style.Mirror.Flag, pass_thru = exponent.Style.PassThru.Flag, forward = exponent.Style.Forward.Flag,
                power = exponent.Power, offset = exponent.Offset,
            }).Called(Named(exponent))],
            ColorTransform.Cdl cdl => [Parameters.Of(new Cdl_parameters {
                forward = cdl.Style.Forward.Flag, clamps = cdl.Style.Clamps.Flag, slope = Directed(cdl.Style, cdl.Slope),
                offset = cdl.Offset, power = Directed(cdl.Style, cdl.Power),
                saturation = Directed(cdl.Style, new Vector3(cdl.Saturation)).X, luma = CdlStyle.Luma,
            }).Called(Named(cdl))],
            ColorTransform.Transfer transfer => transfer.Function is Transfer.Linear ? []
                : [Transferred(transfer.Function, transfer.Inverted).Called(Named(transfer, transfer.Function))],
            ColorTransform.GamutCompression compression => [Parameters.Of(new Gamut_compression_parameters {
                threshold = compression.Compression.Threshold, scale = compression.Compression.Scale, power = compression.Compression.Power, inverted = compression.Inverted.Flag,
            }).Called(Named(compression))],
            ColorTransform.GamutCheck check => [Parameters.NoArguments.Called(Named(check))],
            ColorTransform.Primary primary => [Parameters.Of(ParameterMaps.Map(primary.Correction) with { luminance = primary.Working.Luminance }).Called(Named(primary))],
            ColorTransform.Tone tone => [Parameters.Of(bind => new Tone_parameters {
                zones = bind(Zones(tone.Zones)), style = tone.Style.Parameters, zone_count = (uint)tone.Zones.Count,
            }).Called(Named(tone))],
            ColorTransform.RgbCurve curve => [Parameters.Of(bind => new Rgb_curve_parameters {
                style = curve.Style.Parameters, preserve_hue = curve.PreserveHue,
                curves = bind(Knotted([Some(curve.Red), Some(curve.Green), Some(curve.Blue), Some(curve.Master)])),
            }).Called(Named(curve))],
            ColorTransform.HueCurve curve => [Parameters.Of(bind => new Hue_curve_parameters {
                style = curve.Style.Parameters, luminance = curve.Working.Luminance, curves = bind(Knotted(s_hues.Map(kind => curve.Curves.Find(kind)))),
            }).Called(Named(curve))],
            ColorTransform.HueRange range => [Parameters.Of(new Hue_range_parameters {
                within = Qualified(range.Qualifier, range.Style, range.Working), shift = range.Shift,
                saturation = range.Saturation, gain = range.Gain, isolated = range.Isolated.Flag,
            }).Called(Named(range))],
            ColorTransform.HueWeight weight => [Parameters.Of(Qualified(weight.Qualifier, weight.Style, weight.Working)).Called(Named(weight))],
            ColorTransform.Wheels wheels => [Parameters.Of(new Wheels_parameters {
                global = Wheel(wheels.Controls.Global), shadows = Wheel(wheels.Controls.Shadows),
                midtones = Wheel(wheels.Controls.Midtones), highlights = Wheel(wheels.Controls.Highlights),
                shadows_end = wheels.Controls.ShadowsEnd, highlights_start = wheels.Controls.HighlightsStart,
                highlights_end = wheels.Controls.HighlightsStart + wheels.Controls.HighlightsWidth,
                luminance = wheels.Working.Luminance,
                saturation = new Vector3(wheels.Controls.ShadowSaturation, wheels.Controls.MidtoneSaturation, wheels.Controls.HighlightSaturation),
            }).Called(Named(wheels))],
            ColorTransform.Ramp ramp => [Parameters.Of(bind => new Ramp_parameters {
                luminance = ramp.Working.Luminance, offset = ramp.Colors.Sampling.Offset, colors = bind(new PixelPass.Point(Ramped(ramp.Colors).Colors, ramp.TableEncoding)),
                opacity = bind(Ramped(ramp.Colors).Opacity),
            }).Called(Named(ramp))],
            ColorTransform.ToneCurve curve => [Shaped(curve, input).Called(Named(curve, curve.Shape))],
            ColorTransform.Aces aces => [Parameters.Of(bind => {
                (Aces_rendering rendering, PixelPass tables) = Rendered(aces.Rendering);
                return new Aces_parameters { tables = bind(tables), rendering = rendering, inverted = aces.Inverted.Flag };
            }).Called(Named(aces))],
            ColorTransform.AcesFitted fitted => [Parameters.NoArguments.Called(Named(fitted))],
            ColorTransform.Eetf eetf => [Parameters.Of(new Eetf_parameters {
                source = (float)eetf.Source.Nits, peak = (float)eetf.Peak.Nits, black = eetf.Black, knee_offset = eetf.KneeOffset, signal = eetf.Signal.Range.Parameters,
            }).Called(Named(eetf))],
            ColorTransform.NegativeDesaturation desaturation => [Parameters.NoArguments.Called(Named(desaturation))],
            ColorTransform.PbrNeutral neutral => [Parameters.NoArguments.Called(Named(neutral))],
            ColorTransform.Photoreceptor receptor => [Adapted(receptor, input).Called(Named(receptor))],
            ColorTransform.Film film => [Parameters.Of(Developed(film)).Called(Named(film))],
            ColorTransform.Sequence sequence => sequence.Steps.Bind(step => Color(step, input)),
        };

    internal static Parameters Transferred(Transfer function, bool inverted)
        => (function, new Transfer_parameters { inverted = inverted.Flag }) switch {
            (Transfer.Linear or Transfer.AcesCc, var transfer) => Parameters.Of(transfer),
            (Transfer.Gamma gamma, var transfer) => Parameters.Of(new Transfer_gamma_parameters { transfer = transfer, exponent = gamma.Exponent, offset = gamma.Offset }),
            (Transfer.Pq pq, var transfer) => Parameters.Of(new Transfer_pq_parameters { transfer = transfer, range = pq.Range.Parameters }),
            (Transfer.Hlg hlg, var transfer) => Parameters.Of(new Transfer_hlg_parameters {
                transfer = transfer, range = hlg.Range.Parameters, luminance = Gamut.Rec2020.Luminance,
            }),
            (Transfer.Log log, var transfer) => Parameters.Of(log.Lower.Map(static segment => (segment switch {
                LowerSegment.Logarithmic logarithmic => new Transfer_log_parameters { joint = logarithmic.Joint, below = logarithmic.Curve.Parameters },
                LowerSegment.Power power => new Transfer_log_parameters { joint = power.Joint, scale = power.Scale, shift = power.Shift, exponent = power.Exponent },
            }) with { has_lower = true.Flag, lower = segment.Code }).IfNone(new Transfer_log_parameters()) with { transfer = transfer, curve = log.Curve.Parameters }),
        };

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
            }).Called(Named(difference)),
            PositionalOperation.Contours contours => from levels in Fault.Unless(
                    contours.Step is > 0f and < float.PositiveInfinity && contours.ReferenceLight is > 0f and < float.PositiveInfinity,
                    ImagingReason.Range, (contours.Step, contours.ReferenceLight))
                                                     from hatch in Hatching(contours.Hatch, contours.HatchPitch)
                                                     select Parameters.Of(bind => new Contours_parameters {
                                                         light = bind(contours.Light), above = bind(Lit(contours.Above)), below = bind(Lit(contours.Below)), burn = bind(Lit(contours.Burn)),
                                                         luminance = contours.Working.Luminance, step = contours.Step, burn_stops = contours.BurnStops.IfNone(float.PositiveInfinity),
                                                         saturation = contours.Saturation, dim = contours.Dim, line_width = contours.LineWidth, zero_width = contours.ZeroWidth,
                                                         line_opacity = contours.LineOpacity * new Vector2(contours.Above.Linear.W, contours.Below.Linear.W),
                                                         hatch_pitch = contours.HatchPitch, burn_opacity = contours.BurnOpacity * contours.Burn.Linear.W,
                                                         hatch_geometry = hatch, reference_light = contours.ReferenceLight,
                                                     }).Called(Named(contours)),
            PositionalOperation.Isolation isolation => from hatch in isolation.Hatch.Traverse(held => Hatching(held.Geometry, held.Pitch).Map(geometry => (Style: held, geometry))).As()
                                                       select Parameters.Of(bind => hatch.Fold(
                                                           new Isolation_parameters {
                                                               mask = bind(isolation.Mask), outline = bind(Lit(isolation.Outline)), luminance = isolation.Working.Luminance,
                                                               saturation = isolation.Saturation, dim = isolation.Dim, line_width = isolation.LineWidth,
                                                               outline_opacity = isolation.OutlineOpacity * isolation.Outline.Linear.W, boundary = (float)isolation.Boundary,
                                                           },
                                                           (parameters, pattern) => parameters with {
                                                               hatch = bind(Lit(pattern.Style.Color)),
                                                               hatch_pitch = pattern.Style.Pitch,
                                                               hatch_opacity = pattern.Style.Opacity * pattern.Style.Color.Linear.W,
                                                               hatch_geometry = pattern.geometry,
                                                           })).Called(Named(isolation)),
            PositionalOperation.Pull pull => (pull.Field switch {
                PullField.Illumination illumination => Parameters.Of(bind => new Pull_illumination_parameters {
                    color = bind(Lit(pull.Color)), lens = illumination.Lens.Parameters, alpha = pull.Color.Linear.W, reach = illumination.Reach, highlights = pull.Highlights,
                }),
                PullField.Coverage coverage => Fielded(Postfix(coverage.Field, Matrix3x2.Identity),
                    program => Parameters.Of(bind => new Pull_coverage_parameters {
                        color = bind(Lit(pull.Color)), program = program, alpha = pull.Color.Linear.W, band = coverage.Band, highlights = pull.Highlights,
                    })),
            }).Map(parameters => parameters.Called(Named(pull, pull.Field))),
            PositionalOperation.Matte matte => Parameters.Of(bind => new Matte_parameters { table = bind(matte.Table) }).Called(Named(matte)),
            PositionalOperation.WorldPosition world => Parameters.Of(new World_position_parameters { camera = world.Camera.Parameters, axes = world.Axes }).Called(Named(world)),
            PositionalOperation.PhotonNoise noise =>
                from response in Fault.Unless(noise.Response.ForAll(static profile =>
                    Vector4.GreaterThanOrEqualAll(profile.Weights, Vector4.Zero) && Vector4.LessThanOrEqualAll(profile.Weights, Vector4.One) && profile.Weights != Vector4.Zero),
                    ImagingReason.Range, noise.Response)
                select Parameters.Of(bind => noise.Response.Fold(
                    new Photon_noise_parameters {
                        hot = Scattering(noise.Hot, plane => bind(plane)), size = noise.Size, row = noise.Row,
                        shot = noise.Shot, read = noise.Read, mix = noise.Mix, luminance = noise.Working.Luminance, seed = noise.Seed.Parameters,
                        window = NoiseWindow(noise.Window),
                    },
                    static (parameters, profile) => parameters with {
                        defect_weights = profile.Weights,
                        defect_crosstalk = (float)profile.Crosstalk,
                        defect_softness = (float)profile.Softness,
                    })).Called(Named(noise)),
            PositionalOperation.Grain grain => Parameters.Of(bind => new Grain_parameters {
                draws = grain.Draws.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), sizes = grain.Sizes, seed = grain.Seed.Parameters,
                mix = grain.Mix, luminance = grain.Working.Luminance, shadows = grain.Weights.Shadows, midtones = grain.Weights.Midtones,
                highlights = grain.Weights.Highlights, slopes = grain.Slopes, onset = grain.Onset,
                window = NoiseWindow(grain.Window),
            }).Called(Named(grain)),
            PositionalOperation.BrightPass bright => Parameters.Of(ParameterMaps.Map(bright)).Called(Named(bright)),
            PositionalOperation.DamageMarks damage => Parameters.Of(bind => new Damage_marks {
                specks = Spotted(damage.Specks, plane => bind(plane)), dirt = Spotted(damage.Dirt, plane => bind(plane)), blotches = Spotted(damage.Blotches, plane => bind(plane)),
                scratches = ParameterMaps.Map(damage.Scratches), scratch_count = damage.ScratchCount, scratch_width = damage.ScratchWidth, scratch_drift = damage.ScratchDrift,
                scratch_run = damage.Run, wander = damage.Wander, opacity = damage.Opacity,
                hairs = ParameterMaps.Map(damage.Hairs), hair_count = damage.HairCount, hair_width = damage.HairWidth, hair_length = damage.HairLength, gate = damage.Gate,
                hair_curl = damage.HairCurl, hair_drift = damage.HairDrift, strand_octaves = damage.CurlOctaves.Parameters,
                window = damage.Window.Map(static window => new Vector4(window.Origin.X, window.Origin.Y, window.Extent.Width, window.Extent.Height)).IfNone(Vector4.Zero),
            }).Called(Named(damage)),
            PositionalOperation.FlickerGain flicker => Parameters.Of(new Flicker_gain {
                depth = flicker.Depth, position = flicker.Position, octaves = flicker.Flutter.Parameters, seed = flicker.Seed.Parameters,
            }).Called(Named(flicker)),
            PositionalOperation.VideoNoise tape => Parameters.Of(new Video_noise_parameters {
                level = new Vector2(tape.Luma, tape.Chroma), length = tape.Length, link = tape.Link, lines = tape.Lines, seed = tape.Seed.Parameters,
            }).Called(Named(tape)),
            PositionalOperation.Raster raster => Parameters.Of(new Raster_parameters {
                lines = raster.Lines, interlaced = raster.Interlaced.Flag, count = raster.Count, beam = raster.Beam,
                mask = ParameterMaps.Map(raster.Mask), pitch = (float)raster.Pitch, strength = raster.Strength, depth = (float)raster.Depth,
                misalignment = raster.Misalignment, fade = raster.Fade, sweep = raster.Sweep,
            }).Called(Named(raster)),
            PositionalOperation.Snow snow => Parameters.Of(bind => ParameterMaps.Map(snow, snow.Density.Parameters(plane => bind(plane)))).Called(Named(snow)),
            PositionalOperation.CrossColor cross => Parameters.Of(bind => new Cross_color_parameters {
                lowpass = bind(cross.Lowpass), subcarrier = (float)cross.Standard.Subcarrier,
                phase = (float)double.Ieee754Remainder(cross.Standard.Cycles * cross.Count * cross.Standard.Lines, 1d),
                advance = (float)double.Ieee754Remainder(cross.Standard.Cycles, 1d),
                lines = cross.Lines, alternates = cross.Standard.Alternates.Flag, odd = long.IsOddInteger(cross.Count * cross.Standard.Lines).Flag, amount = cross.Amount,
            }).Called(Named(cross)),
            PositionalOperation.Channels channels => Parameters.Of(bind => new Channels_parameters {
                source = bind(channels.Source), red = channels.Red.Code, green = channels.Green.Code, blue = channels.Blue.Code, alpha = channels.Alpha.Code,
            }).Called(Named(channels)),
            PositionalOperation.Opaque opaque => Parameters.NoArguments.Called(Named(opaque)),
            PositionalOperation.Unpremultiply => Unpremultiply,
            PositionalOperation.Premultiply => Premultiply,
            PositionalOperation.EdgeSource edge => (edge.Source is EdgeSource.Luma luma
                    ? Parameters.Of(new Edge_source_luma_parameters { luminance = luma.Working.Luminance }) : Parameters.NoArguments)
                .Called(Named(edge, edge.Source)),
            PositionalOperation.BokehDepth depth => Defocused(depth),
            PositionalOperation.Reciprocal reciprocal => Parameters.NoArguments.Called(Named(reciprocal)),
        };

    private static KernelDispatch Defocused(PositionalOperation.BokehDepth depth) {
        float rounded = (float)depth.FocusDistance;
        return Parameters.Of(bind => new Bokeh_depth_parameters {
            focus_distance = rounded,
            focus_distance_residual = (float)(depth.FocusDistance - rounded),
            radius_scale = depth.Scale.Parameters(plane => bind(plane)),
            cap = (float)depth.Cap,
        }).Called(Named(depth));
    }

    // --- [KERNELS]

    internal static KernelDispatch Kernel(PixelKernel kernel)
        => new(kernel.Library, kernel.Entry, new Parameters(toArray(kernel.Parameters.Span), kernel.Planes
            .Map(static held => (held.Offset, (TextureBinding)held.Plane)))) {
            WorkUnits = kernel.Taps,
            SupportsRegions = kernel.Library == typeof(ShaderCalls).Assembly || kernel.SupportsRegions,
        };

    internal static Work.Kernel Kernel(PixelKernel kernel, Seq<PixelPass> arguments) => new(Kernel(kernel), arguments, kernel.Tables);

    private static PixelKernel<T> Kernel<T>(Func<Func<PixelPass, metal_table_texture>, T> written) where T : unmanaged
        => Parameters.Bound(written, static (value, planes) => new PixelKernel<T>(value) { Planes = planes });

    // --- [QUANTIZATION]

    internal static KernelDispatch Uniform(QuantizationScheme.Uniform uniform)
        => uniform.Method.Pattern.Match(
            Left: thresholds => Parameters.Of(bind => new Uniform_parameters {
                max_code = uniform.Levels.MaxCode, amount = uniform.Amount,
                dither = Thresholded(thresholds, bind) with { period = uniform.Period },
            })
                .Called(Named(uniform, thresholds)),
            Right: diffusion => Parameters.Of(bind => new Uniform_parameters { max_code = uniform.Levels.MaxCode, amount = uniform.Amount, dither = Diffused(diffusion, bind) })
                .Called(Named(uniform, diffusion)).Diffused(diffusion));

    internal static KernelDispatch Posterized(QuantizationScheme.Posterized posterized)
        => Parameters.Of(bind => new Posterized_parameters {
            max_code = posterized.Levels.MaxCode, amount = posterized.Amount, preserve_hue = posterized.PreserveHue, cell = posterized.Cell,
            thresholds = Thresholded(ThresholdMap.Bayer8, bind).thresholds,
        }).Called(Named(posterized));

    internal static Option<KernelDispatch> Palette(QuantizationScheme.Palette palette)
        => palette.Strength is 0f
            ? None
            : palette.Method.Pattern.Match(
                Left: thresholds => thresholds is ThresholdMap.Rounding
                    ? None
                    : Some(Parameters.Of(bind => new Palette_parameters { strength = palette.Strength, dither = Thresholded(thresholds, bind) with { period = palette.Period } })
                        .Called(Named(palette, thresholds))),
                Right: diffusion => Some(Parameters.Of(bind => new Palette_parameters { strength = palette.Strength, dither = Diffused(diffusion, bind) })
                    .Called(Named(palette, diffusion)).Diffused(diffusion)));

    // --- [COMPOSITING]

    internal static KernelDispatch Composited(PixelPass.Composited composited)
        => Parameters.Of(new Composited_parameters {
            mode = composited.Mode.Code, opacity = composited.Opacity, alpha = composited.Alpha.Code(), masks = (uint)composited.Masks.Count,
        }).Record(composited.Masks.Map(static mask => Parameters.Of(bind => (mask.Key switch {
            MaskKey.Alpha => new Mask_parameters(),
            MaskKey.Lightness lightness => new Mask_parameters { luminance = lightness.Working.Luminance },
            MaskKey.Luminance luminance => new Mask_parameters {
                luminance = luminance.Working.Luminance, levels = new Vector2(luminance.Levels.Low, luminance.Levels.High),
            },
            MaskKey.Clipping clipping => new Mask_parameters { levels = new Vector2(clipping.Levels.Low, clipping.Levels.High) },
        }) with {
            operation = mask.Operation.Code,
            inverted = mask.Inverted.Flag,
            key = mask.Key.Code,
            matte = mask.Matte.Map(matte => bind(matte)).IfNone(default(metal_table_texture)),
        }))).Called(Named(composited)) with { WorkUnits = 1L + composited.Masks.Count };

    // --- [WARPING]

    internal static Fin<KernelDispatch> Warped(PixelPass.Warped warped)
        => from samples in warped.Samples.TraverseM(static sample => Mapped(Parameters.Of(new Warp_sample_parameters { gains = sample.Gains }), sample.Map)).As()
           select Parameters.Of(bind => new Warped_parameters {
               share = warped.Share.Parameters(plane => bind(plane)), samples = (uint)samples.Count,
           }).Record(samples).Called(Named(warped)) with { WorkUnits = warped.Samples.Sum(static sample => WorkUnitsOf(sample.Map) + Window(sample.Map.Sampling)) };

    private static long WorkUnitsOf(CoordinateMap map)
        => map switch {
            CoordinateMap.STMap => 4L,
            CoordinateMap.Offsets offsets => Window(offsets.Sampling),
            CoordinateMap.Gradient gradient => (gradient.Plane.IsSome ? 9L : 8L) * Window(gradient.Sampling),
            CoordinateMap.Composed composed => WorkUnitsOf(composed.First) + WorkUnitsOf(composed.Second),
            CoordinateMap.Displacement { Field: Displacement.Wave wave } => long.Max(wave.Count, 1),
            CoordinateMap.Planar or CoordinateMap.Reprojection or CoordinateMap.Displacement or CoordinateMap.Polar or CoordinateMap.Shaken => 1L,
        };

    private static metal_noise_window NoiseWindow(Option<(PixelExtent Extent, Point Origin)> window)
        => window.Map(static region => new metal_noise_window {
            start = new Vector2(region.Origin.X - region.Extent.Width * 0.5f, region.Origin.Y - region.Extent.Height * 0.5f),
            short_side = region.Extent.ShortSide,
        }).IfNone(default(metal_noise_window));

    private static long Window(Sampling sampling) => long.Max(1L, 4L * sampling.Reach * sampling.Reach);

    private static Fin<Parameters> Mapped(Parameters parameters, CoordinateMap map)
        => (map, new Map_parameters {
            kind = map.Code, sampling = map.Sampling.Code, across = map.Wrap.Across.Code, down = map.Wrap.Down.Code, reach = map.Sampling.Reach,
        }) switch {
            (CoordinateMap.STMap st, var header) => parameters.Record(Parameters.Of(bind => new St_map_map_parameters { map = header, coordinates = bind(st.Coordinates) })),
            (CoordinateMap.Offsets offsets, var header) => parameters.Record(Parameters.Of(bind => new Offsets_map_parameters {
                map = header, plane = bind(offsets.Plane), gain = offsets.Gain,
            })),
            (CoordinateMap.Gradient gradient, var header) => parameters.Record(Parameters.Of(bind => new Gradient_map_parameters {
                map = header, height = bind(gradient.Height), gain = gradient.Gain,
                plane = gradient.Plane.Map(plane => bind(plane)).IfNone(new metal_table_texture()),
                light = gradient.Light.Map(light => bind(light)).IfNone(new metal_table_texture()), refraction = gradient.Refraction, dispersion = gradient.Dispersion,
            })),
            (CoordinateMap.Composed composed, _) => Mapped(parameters, composed.Second).Bind(rewritten => Mapped(rewritten, composed.First)),
            (CoordinateMap.Planar planar, var header) => parameters.Record(Parameters.Of(new Planar_map_parameters { map = header, homography = planar.Homography })),
            (CoordinateMap.Reprojection reprojection, var header) =>
                from output in Window(reprojection.Output)
                from input in Window(reprojection.Input)
                select parameters.Record(Parameters.Of(bind => new Reprojection_map_parameters {
                    map = header, output = reprojection.Output.Parameters, input = reprojection.Input.Parameters, turn = reprojection.Turn,
                    output_window = output.Map(pass => bind(pass)).IfNone(default(metal_table_texture)),
                    input_window = input.Map(pass => bind(pass)).IfNone(default(metal_table_texture)),
                })),
            (CoordinateMap.Displacement displacement, var header) => Displaced(displacement.Field)
                .Map(field => parameters.Record(Parameters.Of(new Displacement_map_parameters {
                    map = header, center = displacement.Center, field = displacement.Field.Code,
                }).Record(field))),
            (CoordinateMap.Polar polar, var header) => parameters.Record(Parameters.Of(new Polar_map_parameters {
                map = header, inverse = polar.Inverse.Flag, center = polar.Center, feather = (float)polar.Feather.Revolutions,
            })),
            (CoordinateMap.Shaken shaken, var header) => parameters.Record(Parameters.Of(new Shaken_map_parameters {
                map = header, shake = ParameterMaps.Map(shaken.Shake), time = shaken.Time, motion = shaken.Motion, placed = shaken.Placed,
            })),
        };

    private static Fin<Option<PixelPass>> Window(Projection lens)
        => lens is Projection.Fitted fitted
            ? PixelExtent.Validated(int.Max(fitted.Extent.Width, fitted.Extent.Height) + 1, 4).Map(extent => Some<PixelPass>(new PixelPass.Filtered(
                new PixelPass.Kernel(new PixelKernel<Fitted_edges>(new Fitted_edges { lens = fitted.Distorted.Parameters }), [], extent), new ImageFilter.RowMinimum())))
            : Option<PixelPass>.None;

    private static Fin<Parameters> Displaced(Displacement field)
        => field switch {
            Displacement.Twirl twirl => Parameters.Of(ParameterMaps.Map(twirl)),
            Displacement.Bulge bulge => Parameters.Of(ParameterMaps.Map(bulge)),
            Displacement.Wave wave => Parameters.Of(new Wave_parameters {
                profile = wave.Profile.Code, count = wave.Count, wavelength = new Vector2(wave.Wavelength.Low, wave.Wavelength.High),
                amplitude = new Vector2(wave.Amplitude.Low, wave.Amplitude.High), amount = wave.Amount, direction = wave.Direction, spread = wave.Spread, shift = wave.Shift,
                decay = wave.Decay, turn = wave.Rings.Map(static ring => (float)ring.Turn.Radians).IfNone(0f),
                radius = wave.Rings.Map(static ring => (float)ring.Radius).IfNone(0f), seed = wave.Seed.Parameters,
            }),
            Displacement.Turbulence turbulence => turbulence.Source.Parameters(turbulence.Time).Map(source => Parameters.Of(new Turbulence_parameters {
                source = source, amount = turbulence.Amount, seed = turbulence.Seed.Parameters,
            })),
            Displacement.Kaleidoscope kaleidoscope => Parameters.Of(ParameterMaps.Map(kaleidoscope)),
        };

    // --- [GENERATED]

    internal static Fin<Work> Generated(PixelPass.Generated generated)
        => (generated.Field switch {
            Enhancement filter => Encode(filter, generated.Extent),
            Reprojection projected => Encode(projected, generated.Extent),
            Finishing finish => Encode(finish),
            Drafting drawing => Encode(drawing),
            Shading shade => Encode(shade, generated.Extent),
            Matching match => Encode(match, generated.Extent),
            ProceduralField.Fog fog =>
                from noise in fog.Variation is 0f ? default(metal_noise_source_parameters) : fog.Source.Parameters(fog.Time)
                select (Work)Kernel(
                Kernel(bind => new Fog_layer {
                    density = fog.Density.Parameters(bind), falloff = fog.Falloff, up = fog.Up, sun = fog.Sun, glow = fog.Glow, forward = fog.Forward,
                    lens = fog.Lens.Parameters, noise = noise, frame = fog.Frame, seed = fog.Seed.Parameters,
                    start = fog.Extinction.Start, extinction = 1f / fog.Extinction.AttenuationLength,
                    cutoff = fog.Extinction.Cutoff.IfNone(float.PositiveInfinity), variation = fog.Variation,
                }) with { Taps = 1L + (long)float.Ceiling(noise.octaves.detail) },
                [Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer), fog.Depth]),
            ProceduralField.Starfield { Settings: var sky } starfield =>
                from nebula in sky.UsesNebulaNoise ? sky.Nebula.Parameters(starfield.Stars.Time) : default(metal_noise_source_parameters)
                from dust in (sky.Dust > 0f ? sky.DustNoise : default).Traverse(source => source.Parameters(starfield.Stars.Time)).As()
                select (Work)Kernel(
                    Kernel(bind => new Starfield_layer {
                        stars = new metal_star_parameters {
                            elements = Scattering(starfield.Stars, bind), streak = starfield.Streak, flight = starfield.Flight, halo = sky.Halo, spikes = sky.Spikes,
                            points = sky.Points, twinkle = sky.Twinkle, rate = sky.TwinkleRate,
                        },
                        nebula = nebula, frame = starfield.Frame, within = starfield.Shares, star_colors = (uint)starfield.StarColors.Samples.Length,
                        nebula_density = sky.NebulaDensity, nebula_gain = Gain(sky.NebulaExposure), dust = sky.Dust, dimming = 1f - float.Exp2(sky.SkyExposure),
                        dust_noise = dust.IfNone(nebula), nebula_mask = starfield.NebulaMask.Map(bind).IfNone(default(metal_table_texture)),
                        dust_mask = starfield.DustMask.Map(bind).IfNone(default(metal_table_texture)), dust_band = new Vector2(UnitInterval(sky.DustBand.X), UnitInterval(sky.DustBand.Y)),
                        extinction = new Vector3(Nonnegative(sky.Extinction.X), Nonnegative(sky.Extinction.Y), Nonnegative(sky.Extinction.Z)),
                        nebula_power = float.IsFinite(sky.NebulaPower) ? float.Max(float.BitIncrement(1f) - 1f, sky.NebulaPower) : 2f,
                        nebula_alignment = UnitInterval(sky.NebulaAlignment), dust_alignment = UnitInterval(sky.DustAlignment),
                        variation = new Vector2(Nonnegative(float.Abs(sky.SizeVariationStops)), Nonnegative(float.Abs(sky.BrightnessVariationStops))),
                        jitter = sky.PlacementJitter.Map(UnitInterval).IfNone(-1f),
                        spike_rotation = double.IsFinite(sky.SpikeRotation.Radians) ? (float)double.Ieee754Remainder(sky.SpikeRotation.Radians, double.Tau) : 0f,
                        spike_width = Nonnegative(sky.SpikeWidth),
                    }) with { Taps = 4L * starfield.Stars.Levels },
                    [Table([.. starfield.StarColors.Samples, .. starfield.NebulaColors.Samples], starfield.Encoding.Transfer)]),
            ProceduralField.SkyProfile profile => Fault.Unless(profile.Band is > 0f and <= 1f, ImagingReason.Range, profile.Band)
                .Map<Work>(_ => new Work.Kernel(
                    Parameters.Of(new Sky_profile { band = profile.Band }).Called("sky_profile") with {
                        Tile = Some(new MTLSize(256, 1, 1)),
                        Block = (generated.Extent.Width, generated.Extent.Height),
                        WorkUnits = 2560L,
                    },
                    [profile.Input], Extent: Some(generated.Extent))),
            ProceduralField.SkyKey sky => SkyMatte(sky, generated.Extent),
            ProceduralField.LevelKey level => Fault.Unless(level.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, level.Softness)
                .Map<Work>(_ => Kernel(new PixelKernel<Level_key>(new Level_key {
                    luminance = level.Channel is EdgeSource.Luma luma ? luma.Working.Luminance : Vector3.Zero,
                    low = level.Levels.Low, high = level.Levels.High, softness = level.Softness,
                    channel = level.Channel.Code,
                }), [level.Input])),
            ProceduralField.GeometryKey geometry => Fault.Unless(float.IsFinite(geometry.Low) && float.IsFinite(geometry.High), ImagingReason.Range, (geometry.Low, geometry.High))
                .Map<Work>(_ => Kernel(new PixelKernel<Geometry_key>(new Geometry_key {
                    axis = geometry.Axis.IfNone(Vector3.Zero), low = geometry.Low, high = geometry.High,
                    kind = (geometry.Axis.IsSome, geometry.Depth.IsSome) switch {
                        (false, _) => Geometry_key_code.distance,
                        (true, true) => Geometry_key_code.elevation,
                        (true, false) => Geometry_key_code.facing,
                    },
                }), [geometry.Guide, geometry.Depth.IfNone(geometry.Guide)])),
            ProceduralField.Peaks peaks => Kernel(
                new PixelKernel<Peak_key>(new Peak_key { luminance = peaks.Working.Luminance, stops = peaks.Stops, within = peaks.Within }),
                [peaks.Input, peaks.Finest, peaks.Fine, peaks.Coarse, peaks.Coarsest, peaks.Brightest]),
            ProceduralField.CellMeans means => new Work.Kernel(Parameters.NoArguments.Called(Named(means)), [means.Input]),
            ProceduralField.MosaicCells mosaic =>
                from means in ProceduralField.CellMeans.Fit(mosaic.Input, generated.Extent, mosaic.Cell, mosaic.Cell)
                select (Work)new Work.Kernel(
                    Parameters.Of(new Mosaic_finish { grout = mosaic.Grout, bevel = mosaic.Bevel, light = mosaic.Light }).Called(Named(mosaic)),
                    [mosaic.Input, means, Table(mosaic.Encoding, mosaic.GroutColor)]),
            ProceduralField.MosaicSites mosaic => Sites(mosaic, generated.Extent),
            ProceduralField.Halftone halftone => Kernel(
                new PixelKernel<Halftone_plates>(new Halftone_plates {
                    cyan = halftone.Cyan.Frame(halftone.Pitch), magenta = halftone.Magenta.Frame(halftone.Pitch),
                    yellow = halftone.Yellow.Frame(halftone.Pitch), key = halftone.Key.Frame(halftone.Pitch),
                    luminance = halftone.Encoding.Gamut.Luminance, cross_onset = halftone.CrossOnset, spot = halftone.Spot.Code, separation = halftone.Separation.Code,
                    dot_gain = halftone.DotGain, black_replacement = halftone.BlackReplacement, ink_limit = halftone.InkLimit, ink_gamma = halftone.InkGamma,
                    center_offset = halftone.CenterOffset,
                }),
                [halftone.Input, Table(halftone.Encoding, [.. halftone.Ink.Cons(halftone.Paper.ToSeq())])]),
            ProceduralField.GlyphTiles tiles =>
                from aspect in tiles.Aspect.Match(
                    Some: static ratio => ratio,
                    None: () => GlyphFonts.Open(tiles.Atlas.Font, 1).Map(static font => {
                        using AppKit.NSFont face = font;
                        return (float)(face.MaximumAdvancement.Width / (face.Ascender - face.Descender + face.Leading));
                    }))
                from means in ProceduralField.CellMeans.Fit(tiles.Input, generated.Extent, tiles.Atlas.Cell * aspect, tiles.Atlas.Cell)
                let atlas = new PixelPass.Generated(tiles.Atlas.Extent, tiles.Atlas)
                from atlasMeans in ProceduralField.CellMeans.Fit(atlas, atlas.Extent, tiles.Atlas.Side, tiles.Atlas.Side)
                from ranks in PixelExtent.Validated(tiles.Atlas.Elements.Count, 1)
                let alignment = new PixelPass.Kernel(new PixelKernel<Glyph_alignment>(new Glyph_alignment {
                    luminance = tiles.Encoding.Gamut.Luminance, follow = tiles.FollowEdges,
                }), [means], means.Extent)
                select (Work)Kernel(
                    Kernel(bind => new Glyph_tiles {
                        luminance = tiles.Encoding.Gamut.Luminance, coloring = tiles.Coloring.Code,
                        saturation = tiles.Saturation, jitter = tiles.Jitter, side = (uint)tiles.Atlas.Side,
                        seed = tiles.Seed.Parameters, alignment = tiles.FollowEdges > 0f ? bind(alignment) : default,
                    }),
                    [
                        tiles.Input, atlas, means, new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "glyph_ranks"), [atlasMeans], ranks),
                        Table(tiles.Encoding, tiles.Text, tiles.Background),
                    ]),
            ProceduralField.DepthMeters depth => Kernel(new PixelKernel<Depth_meters>(new Depth_meters { meters = depth.Meters }), [depth.Distances]),
            ProceduralField.UnitNormals normals => new Work.Kernel(Parameters.NoArguments.Called(Named(normals)), [normals.Sums]),
            ProceduralField.ReferenceScene scene =>
                from table in PixelTable.Row([.. scene.Highlights.Bind(static highlight => Seq(new Vector4(highlight.Center,
                    highlight.Sharpness, highlight.Intensity), new Vector4(highlight.Color, 0f))), Vector4.Zero])
                select (Work)Kernel(new PixelKernel<Reference_scene>(ParameterMaps.Map(scene.Lighting)) { Taps = table.Width, Tables = [table] }, []),
            ProceduralField.Flare flare =>
                from visible in Visible(flare, generated.Extent)
                let ramps = Seq<(RampTable Colors, Func<Flare_spectra, Flare_ramp, Flare_spectra> Place)>(
                    (flare.HotspotColors, static (held, ramp) => held with { hotspot = ramp }),
                    (flare.StarburstColors, static (held, ramp) => held with { starburst = ramp }),
                    (flare.BarColors, static (held, ramp) => held with { bar = ramp }),
                    (flare.RingColors, static (held, ramp) => held with { ring = ramp }),
                    (flare.GhostColors, static (held, ramp) => held with { ghosts = ramp }))
                let bar = double.SinCos(flare.BarAngle.Radians)
                select (Work)Kernel(
                new PixelKernel<Flare_layer>(new Flare_layer {
                    anchor = Anchored(flare.Anchor), streaks = flare.Streaks.Parameters,
                    iris = flare.Aperture.Parameters, field = flare.Field.Parameters, draws = flare.Draws.Parameters,
                    spectra = ramps.Fold((Start: 0U, Spectra: default(Flare_spectra)), static (held, row) => (
                        held.Start + (uint)row.Colors.Samples.Length,
                        row.Place(held.Spectra, new Flare_ramp { first = held.Start, count = (uint)row.Colors.Samples.Length, offset = row.Colors.Sampling.Offset }))).Spectra,
                    frame = flare.Frame, hotspot_gain = Gain(flare.HotspotExposure), hotspot_size = flare.HotspotSize, hotspot_band = flare.HotspotBand,
                    starburst_gain = Gain(flare.StarburstExposure), starburst_length = flare.StarburstLength, starburst_density = flare.StarburstDensity,
                    starburst_sharpness = flare.StarburstSharpness, shimmer = flare.Shimmer, bar_gain = Gain(flare.BarExposure), bar_length = flare.BarLength,
                    bar_thickness = flare.BarThickness, bar_turn = new Vector2((float)bar.Sin, (float)bar.Cos),
                    ring_gain = Gain(flare.RingExposure), ring_radius = flare.RingRadius, ring_width = flare.RingWidth, ring_band = flare.RingBand,
                    ring_magnification = flare.RingMagnification, ghost_gain = Gain(flare.GhostExposure), ghost_size = flare.GhostSize, ghost_first = flare.GhostFirst,
                    ghost_last = flare.GhostLast, ghost_variation = flare.GhostVariation,
                    ghost_softness = flare.GhostSoftness, ghost_count = flare.GhostCount, fringe = flare.Fringe,
                    bar_fall = flare.BarFalloff, ghost_spacing = flare.GhostSpacing,
                }) { Taps = flare.GhostExposure.IsSome ? 1L + int.Max(flare.GhostCount, 0) : 1L },
                [
                    Table([.. ramps.Bind(static row => toSeq(row.Colors.Samples))], flare.Encoding.Transfer),
                    visible,
                ]),
            ProceduralField.Rays rays => Marched(rays, generated.Extent),
            ProceduralField.Normals normals => new Work.Kernel(NormalDispatch(normals)),
            ProceduralField.Tiled tiled => new Work.Kernel(Parameters.Of(bind => new metal_tiled_parameters {
                tile = bind(tiled.Tile), frame = tiled.Frame, has_seed = tiled.Seed.IsSome.Flag,
                seed = tiled.Seed.Map(static seed => seed.Parameters).IfNone(new metal_seed_parameters()),
            }).Called(Named(tiled))),
            ProceduralField.Spectral spectral => new Work.Speckled(spectral, generated.Extent),
            ProceduralField.Distance distance => Interpreted(distance, Postfix(distance.Field, distance.Frame), static header => Parameters.Of(header)),
            ProceduralField.ScatterCoverage scattered => new Work.Kernel(Parameters.Of(bind => new metal_scatter_coverage_parameters {
                scatter = Scattering(scattered.Elements, plane => bind(plane)), softness = scattered.Softness,
            }).Called(Named(scattered)) with { WorkUnits = 9L * scattered.Elements.Levels }),
            ProceduralField.Focus focus => Interpreted(focus, Postfix(focus.Region, focus.Frame), header =>
                Parameters.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap })),
            ProceduralField.Spread spread => spread.Function switch {
                PointSpread.Veiling veiling => new Work.Veiled(spread, veiling, generated.Extent),
                PointSpread.Diffraction diffraction => new Work.Diffracted(diffraction, generated.Extent),
                PointSpread.Bokeh bokeh => new Work.Kernel(
                    Parameters.Of(new metal_spread_bokeh_parameters {
                        iris = bokeh.Iris.Parameters, fringe = (float)bokeh.Fringe,
                        radii = bokeh.Radii,
                    }).Called(Named(spread, bokeh))),
            },
            ProceduralField.Surface surface => (surface.Glass, new Surface_parameters { scale = surface.Scale, seed = surface.Seed.Parameters }) switch {
                (GlassSurface.Raindrops rain, _) => surface.Drops.ToFin(Fault.Of(MetalReason.Missing, rain))
                .Map<Work>(placed => new Work.Kernel(Parameters.Of(bind => new Surface_raindrops_parameters {
                    elements = Scattering(placed, plane => bind(plane)), variation = rain.Variation, softness = rain.Softness, lens = rain.Lens,
                    trails = rain.Trails, direction = (float)rain.Direction.Radians, length = rain.Length,
                }).Called(Named(surface, rain)) with { WorkUnits = 9L * placed.Levels })),
                (GlassSurface.Frosted frosted, var header) => new Work.Kernel(
                    Parameters.Of(new Surface_frosted_parameters { surface = header, octaves = frosted.Octaves.Parameters }).Called(Named(surface, frosted))),
                (GlassSurface.Blocks or GlassSurface.Canvas or GlassSurface.TinyLens, var header) => new Work.Kernel(Parameters.Of(header).Called(Named(surface, surface.Glass))),
            },
            ProceduralField.Glyphs glyphs => Fault.Unless(generated.Extent == glyphs.Extent, MetalReason.Mismatch, (generated.Extent, glyphs.Extent))
                .Map<Work>(_ => new Work.Glyphs(glyphs)),
            ProceduralField.Noise noise => noise.Source.Parameters(noise.Time, noise.FourthCoordinate).Map<Work>(source => new Work.Kernel(
                Parameters.Of(new metal_noise_parameters {
                    source = source, frame = noise.Frame, seed = noise.Seed.Parameters, fourth_coordinate = noise.FourthCoordinate,
                }).Called(Named(noise)))),
            ProceduralField.STMap stMap => Mapped(Parameters.NoArguments, stMap.Map).Map<Work>(map =>
                new Work.Kernel(Parameters.Of(new St_map_parameters { width = (uint)stMap.Source.Width, height = (uint)stMap.Source.Height }).Record(map)
                    .Called(Named(stMap)) with { WorkUnits = WorkUnitsOf(stMap.Map) })),
            ProceduralField.NoiseLayer layer =>
                from noise in layer.Source.Parameters(layer.Time)
                from warp in layer.Warp is 0f ? default(metal_noise_source_parameters) : (layer.Source with { Basis = layer.WarpBasis }).Parameters(layer.Time)
                let vortex = layer.Vortex.IfNone(VortexField.Default)
                select (Work)Kernel(
                    Kernel(bind => new Noise_layer {
                        noise = noise, warp_basis = warp,
                        frame = layer.Frame, seed = layer.Seed.Parameters, colors = (uint)layer.Colors.Samples.Length,
                        warp = layer.Warp, has_vortex_shape = layer.Vortex.IsSome.Flag,
                        arms = vortex.Arms, twist = (float)vortex.Twist.Revolutions, radius = vortex.Radius, tunnel = vortex.Tunnel, turns = vortex.Turns(layer.Time),
                        envelope_reciprocal = layer.Envelope.Map(static envelope => Vector2.One / new Vector2(envelope.Width, envelope.Height)).IfNone(Vector2.Zero),
                        has_extinction = layer.Extinction.IsSome.Flag, extinction = layer.Extinction.IfNone(0f), contrast = layer.Contrast,
                        flame = layer.Flame.Map(static flame => new Vector2(flame.Width, flame.Height)).IfNone(Vector2.Zero), lean = layer.Lean, flicker = layer.Flicker,
                        lighting = layer.Lighting, shadow = layer.Shadow, bank = layer.Bank, within = layer.Shares,
                        sparks = layer.Sparks.Map(scatter => Scattering(scatter, bind)).IfNone(default(metal_scatter_parameters)),
                        leaks = layer.Leaks.Map(scatter => Scattering(scatter, bind)).IfNone(default(metal_scatter_parameters)),
                    }),
                    [Table([.. layer.Colors.Samples, .. layer.Glow.ToSeq().Bind(static ramp => toSeq(ramp.Samples))], layer.Encoding.Transfer)]),
            ProceduralField.Particles particles => Particled(particles, generated.Extent),
            ProceduralField.RampGradient gradient => Kernel(
                new PixelKernel<Ramp_gradient>(new Ramp_gradient { frame = gradient.Frame, extent = gradient.Extent, kind = gradient.Kind.Code }),
                Summed(gradient.Colors, gradient.Encoding, WaveProfile.Saw)),
            ProceduralField.Stripes stripes => Striped(stripes),
            ProceduralField.CornerColors corners => new Work.Kernel(
                Parameters.Of(corners.Ease).Called(Named(corners)), [Table(corners.Encoding, corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft)]),
            ProceduralField.ColorFieldLayer field => Kernel(
                new PixelKernel<Color_field_layer>(new Color_field_layer {
                    falloff = field.Falloff, grain = field.Grain,
                    hue = field.Hue, seed = field.Seed.Parameters,
                }), [field.Points]),
            ProceduralField.Grid grid => Kernel(
                new PixelKernel<Grid_layer>(new Grid_layer {
                    frame = grid.Frame, seed = grid.Seed.Parameters, pattern = grid.Pattern.Code, row_height = grid.Lattice.RowHeight,
                    brick_width = grid.Lattice.BrickWidth, offset = grid.Lattice.Offset,
                    offset_frequency = grid.Lattice.OffsetFrequency, squash = grid.Lattice.Squash,
                    squash_frequency = grid.Lattice.SquashFrequency, mortar_size = grid.Lattice.MortarSize,
                    band = grid.Lattice.Band, color_spread = grid.ColorSpread,
                }),
                [Table(grid.Encoding, grid.Line, grid.Cell, grid.Alternate)]),
            ProceduralField.ShapeLayer shape => Kernel(
                new PixelKernel<Shape_layer>(new Shape_layer {
                    frame = shape.Frame, gate = shape.EdgeNoise.Parameters, seed = shape.Seed.Parameters, band = shape.Band,
                    outline_offset = shape.OutlineOffset, outline_width = shape.OutlineWidth,
                    roughness = shape.Roughness, inverted = shape.Inverted.Flag, roughness_frequency = shape.RoughnessFrequency,
                }),
                [shape.Distances, Table(shape.Encoding, [.. shape.Outline.Cons(shape.Fill.ToSeq())])]),
            ProceduralField.ShapeCopies copies => Interpreted(copies, Postfix(copies.Field, Matrix3x2.Identity),
                    program => Parameters.Of(bind => new Shape_copies {
                        program = program, elements = Scattering(copies.Elements, plane => bind(plane)),
                        radius = copies.Radius, turn = copies.Turn, size_spread = copies.SizeSpread,
                        style = new Shape_layer {
                            frame = Matrix3x2.Identity, gate = copies.EdgeNoise.Parameters, seed = copies.Seed.Parameters, band = copies.Band,
                            outline_offset = copies.OutlineOffset, outline_width = copies.OutlineWidth, roughness = copies.Roughness,
                            inverted = copies.Inverted.Flag, roughness_frequency = copies.RoughnessFrequency,
                        },
                    }), 9L * copies.Elements.Levels, [Table(copies.Encoding, [.. copies.Outline.Cons(copies.Fill.ToSeq())])]),
            ProceduralField.Bolt bolt =>
                from paths in PixelExtent.Validated((1 << ProceduralField.Bolt.Levels) + 1, int.CreateSaturating(1L + bolt.Branches))
                select (Work)Kernel(new PixelKernel<Bolt_field>(new Bolt_field {
                    frame = bolt.Frame, gain = Gain(bolt.Glow),
                    reach = bolt.GlowReach,
                }) { Taps = (long)paths.Width * paths.Height }, [new PixelPass.Kernel(new PixelKernel<Bolt_path>(ParameterMaps.Map(bolt)), [], paths)]),
            ProceduralField.GlitchOffsets offsets => Kernel(Kernel(bind => ParameterMaps.Map(offsets, Scattering(offsets.Blocks, bind))), []),
            ProceduralField.GlitchCorruption corruption => Kernel(Kernel(bind => ParameterMaps.Map(corruption, Scattering(corruption.Blocks, bind))), [corruption.Planes]),
            ProceduralField.VideoSync sync =>
                from table in PixelTable.Row(sync.JitterTaps.IsDefault ? [] : [.. sync.JitterTaps.Select(static tap => new Vector4((float)tap, 0f, 0f, 0f))])
                select (Work)Kernel(new PixelKernel<Video_sync>(ParameterMaps.Map(sync)) { Taps = table.Width, Tables = [table] }, []),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    internal static KernelDispatch NormalDispatch(ProceduralField.Normals normals)
        => Parameters.Of(new metal_normals_parameters {
            seed = normals.Seed.Parameters,
            has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0),
        }).Called(Named(normals));

    private static Work.Kernel Marched(ProceduralField.Rays rays, PixelExtent extent)
        => Kernel(
            new PixelKernel<Ray_march>(new Ray_march {
                anchor = Anchored(rays.Anchor), seed = rays.Seed.Parameters, reach = rays.Reach, jitter = rays.Jitter,
                gain = rays.Strength, falloff = rays.Falloff, samples = (uint)rays.Samples,
            }) {
                Taps = rays.Samples,
            },
            [
                rays.Occluders.Match(
                    Some: PixelPass (depth) => new PixelPass.Kernel(new PixelKernel<Ray_occlusion>(new Ray_occlusion { anchor = Anchored(rays.Anchor) }),
                        [rays.Light, depth], extent),
                    None: () => rays.Light),
                Table(rays.Encoding, rays.Tint),
            ]);

    private static Fin<Work> Sites(ProceduralField.MosaicSites mosaic, PixelExtent extent) {
        Mosaic_sites parameters = new() {
            pitch = mosaic.Pitch, cells = mosaic.Sites.Parameters, seed = mosaic.Seed.Parameters,
            finish = new Mosaic_finish { grout = mosaic.Grout, bevel = mosaic.Bevel, light = mosaic.Light },
        };
        bool plain = mosaic.Pitch >= 1f
            && mosaic.Sites is NoiseBasis.Voronoi { Noise: { Dimensions: var dimensions, Feature: var feature, Smoothness: 0f, Octaves.Detail: 0f } }
            && dimensions == NoiseDimensions.Two && feature == VoronoiFeature.F1;
        Fin<PixelPass> means = plain
            ? from grid in PixelExtent.Validated(
                  int.CreateSaturating(double.Ceiling(extent.Width / (double)mosaic.Pitch) + 4d),
                  int.CreateSaturating(double.Ceiling(extent.Height / (double)mosaic.Pitch) + 4d))
              from fine in mosaic.Pitch > 4f
                  ? ProceduralField.CellMeans.Fit(mosaic.Input, extent, mosaic.Pitch / 4d, mosaic.Pitch / 4d).Map(static PixelPass (pass) => pass)
                  : mosaic.Input
              select (PixelPass)new PixelPass.Kernel(new PixelKernel<Mosaic_sites>(parameters) with { Entry = "mosaic_site_means", Taps = 100L }, [mosaic.Input, fine], grid)
            : ProceduralField.CellMeans.Fit(mosaic.Input, extent, mosaic.Pitch, mosaic.Pitch).Map(static PixelPass (pass) => pass);
        return means.Map<Work>(average => Kernel(new PixelKernel<Mosaic_sites>(parameters), [mosaic.Input, average, Table(mosaic.Encoding, mosaic.GroutColor)]));
    }

    private static Work.Kernel Striped(ProceduralField.Stripes stripes) {
        (double sine, double cosine) = double.SinCos(stripes.Bend.Radians);
        return Kernel(
            new PixelKernel<Stripe_layer>(new Stripe_layer {
                frame = stripes.Frame, bend = new Vector2((float)cosine, (float)sine), wavelength = stripes.Wavelength, start = stripes.Start, radial = stripes.Radial,
            }),
            Summed(stripes.Colors, stripes.Encoding, stripes.Profile, stripes.Duty));
    }

    private static Fin<Work> Particled(ProceduralField.Particles particles, PixelExtent extent) {
        Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> lattices = particles.Lattices(extent);
        return from motes in PixelExtent.Validated(int.CreateSaturating(lattices.Sum(static held => (double)held.Window.Z * held.Window.W)),
            (extent.Height - 1) / ProceduralField.Particles.Band + 1)
               from lattice in PixelTable.Row(lattices.Bind(static held => Seq(held.Window, held.Travel, held.Slice)).AsSpan())
               from nodes in PixelTable.Row([.. particles.Nodes.Map(static node => new Vector4(node, 0f, 0f))])
               from quadrature in Quadrature
               from planes in PixelExtent.Validated(motes.Width, 5 * motes.Height)
               let field = new PixelPass.Kernel(
                   Kernel(bind => new Dust_field { particles = Layered(bind), width = (uint)extent.Width, height = (uint)extent.Height }) with {
                       Taps = lattices.Count,
                       Tables = [lattice],
                   }, [], planes)
               let bounds = new PixelPass.Kernel(Unary("dust_order", 1L), [field], motes)
               select (Work)Kernel(
                   Kernel(Layered) with { Taps = long.Max(16L, motes.Width / 32L) * (nodes.Width + 1L), Tables = [nodes, quadrature] },
                   [
                       new PixelPass.Sorted(bounds, s_descending),
                       Table([.. particles.Colors.Samples, .. particles.Coating.Samples, .. particles.Glow.Samples], particles.Encoding.Transfer),
                       field,
                   ]);

        Particle_layer Layered(Func<PixelPass, metal_table_texture> bind)
            => new() {
                wind = particles.Wind.Parameters, glint = s_glint, elements = Scattering(particles.Elements, bind),
                scene = particles.Scene.Map(held => bind(held.Depth)).IfNone(default(metal_table_texture)), disc = particles.Aperture.Parameters, velocity = particles.Velocity,
                softness = particles.Softness, shutter = (float)particles.Shutter, depth = particles.Depth, focal = (float)particles.Focal, defocus = particles.Defocus,
                turbulence = particles.Turbulence, eddy = particles.Eddy, evolution = particles.Evolution,
                radiance = particles.Radiance.Map(static exposure => float.Exp2(exposure)).IfNone(0f),
                incandescence = particles.Incandescence, fade = particles.Fade, fringe = particles.Fringe, twinkle = particles.Twinkle, twinkle_rate = particles.TwinkleRate,
                nearest = particles.Scene.Map(static held => held.Nearest).IfNone(0f), haze = particles.Haze, cooling = particles.Cooling,
                emitter = particles.Emitter, launch = particles.Launch, rim = particles.Rim, cat_eye = particles.CatEye,
                drop_range = particles.DropRange, gravity = particles.Gravity,
                band = ProceduralField.Particles.Band, covering = particles.Covering.Flag,
                colors_count = (uint)particles.Colors.Samples.Length, coating_count = (uint)particles.Coating.Samples.Length, glow_count = (uint)particles.Glow.Samples.Length,
            };
    }

    private static Fin<PixelPass> Visible(ProceduralField.Flare flare, PixelExtent extent)
        => flare.Occluders.Match(
            Some: depth => {
                float radius = (float)((double)flare.HotspotSize * extent.ShortSide);
                int side = int.CreateSaturating(2d * float.Ceiling(radius) + 2d);
                return PixelExtent.Validated(side, side).Map<PixelPass>(size => new PixelPass.Measured(
                    new PixelPass.Kernel(new PixelKernel<Flare_occlusion>(new Flare_occlusion { anchor = Anchored(flare.Anchor), radius = radius }), [depth], size),
                    new Measurement.Luminance(FrameStatistic.MeanColor, flare.Encoding.Gamut)));
            },
            None: static () => s_seen);

    private static Anchor_parameters Anchored(LightAnchor anchor)
        => anchor switch {
            LightAnchor.Screen screen => new Anchor_parameters { position = screen.Position },
            LightAnchor.Projected projected => new Anchor_parameters { camera = projected.Camera.Parameters, target = projected.Target, projected = 1u },
        };

    private static float Nonnegative(float value) => float.IsFinite(value) ? float.Max(0f, value) : 0f;
    private static float UnitInterval(float value) => float.Min(1f, Nonnegative(value));
    private static float Gain(Option<float> exposure) => exposure.Map(static held => float.Exp2(held)).IfNone(0f);

    private static Spot_parameters Spotted(SpotMarks spots, Func<PixelPass, metal_table_texture> bind)
        => new() { elements = Scattering(spots.Elements, bind), mark = ParameterMaps.Map(spots.Mark), softness = spots.Softness };

    // --- [VARIATION]

    private static metal_scatter_parameters Scattering(PointScatter scatter, Func<PixelPass, metal_table_texture> bind)
        => new() {
            density = scatter.Density.Parameters(bind), size = scatter.Size.Parameters(bind),
            gain = scatter.Gain.Parameters(bind), seed = scatter.Seed.Parameters, spacing = scatter.Spacing,
            evenness = scatter.Evenness, growth = scatter.Growth, rise = scatter.Rise, lifetime = (float)scatter.Lifetime,
            onset = scatter.Onset, time = (float)scatter.Time, zoom = scatter.Zoom,
            parallax = scatter.Parallax, fade = scatter.Fade, levels = (uint)scatter.Levels, flying = scatter.Flying.Flag, travel = scatter.Travel,
        };

    // --- [TABLES]

    private static readonly ConditionalWeakTable<SignalLight, PixelPass> s_lights = [];
    private static readonly ConditionalWeakTable<RampTable, StrongBox<(PixelPass Colors, Fin<PixelTable> Opacity)>> s_ramps = [];
    private static readonly ConditionalWeakTable<AcesRendering, StrongBox<(Aces_rendering Rendering, PixelPass Tables)>> s_aces = [];
    private static readonly Seq<HueCurveKind> s_hues = toSeq(HueCurveKind.Items.OrderBy(static kind => kind.Code)).Strict();
    private static readonly PixelExtent s_texel = PixelExtent.Validated(1, 1).ThrowIfFail();
    private static readonly PixelExtent s_acesColumns = PixelExtent.Validated(362, 2).ThrowIfFail();
    private static readonly PixelExtent s_rampBins = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelExtent s_rampBlocks = PixelExtent.Validated(8, 8).ThrowIfFail();
    private static readonly PixelPass s_seen =
        PixelPass.Table([new Vector4(1f, 0f, 0f, 1f)]).ThrowIfFail();
    internal static Fin<PixelTable> Quadrature { get; } = PixelTable.Row([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))]);
    private static readonly SortOrder s_descending = SortOrder.Keyed.Validated(0, @descending: true).ThrowIfFail();
    private static readonly metal_noise_source_parameters s_glint =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, NoiseBasis.Perlin.Plain.Noise.Octaves, 0f, Fractal.Fbm, 0f, 1f)).Parameters;

    private static Fin<Hatch_geometry> Hatching(HatchGeometry geometry, float pitch)
        => Fault.Unless(pitch is >= 0f and < float.PositiveInfinity && geometry.FilterWidth is >= 0f and < float.PositiveInfinity
                && double.IsFinite((double)geometry.Normal.Radians), ImagingReason.Range, (pitch, geometry.FilterWidth, geometry.Normal))
            .Map(_ => new Hatch_geometry {
                turn = (float)double.Ieee754Remainder((double)geometry.Normal.Radians - (double)HatchGeometry.Default.Normal.Radians, double.Tau),
                duty = (float)geometry.Duty, phase = (float)geometry.Phase, filter_width = geometry.FilterWidth,
            });

    internal static PixelPass Lit(SignalLight light)
        => s_lights.GetValue(light, static signal => new PixelPass.Point(
            new PixelPass.Kernel(new PixelKernel<Signal_color>(new Signal_color { color = new Vector4(signal.Linear.AsVector3(), 1f) }), [], s_texel),
            signal.Encoding));

    internal static Seq<PixelPass> Lights(ImageFilter filter)
        => (filter switch {
            ImageFilter.Lines lines => lines.Underlay.IsSome ? Seq(lines.Line) : [lines.Line, lines.Under],
            ImageFilter.Outlines outlines => outlines.Strokes.Map(static stroke => stroke.Color).Add(outlines.Paper),
            ImageFilter.Gaussian or ImageFilter.Separable or ImageFilter.Correlation or ImageFilter.Box or ImageFilter.Integral or ImageFilter.Laplacian
                or ImageFilter.AdaptiveSharpen or ImageFilter.Dilate or ImageFilter.Crop or ImageFilter.Scale or ImageFilter.Transpose
                or ImageFilter.CumulativeSum or ImageFilter.RowMinimum or ImageFilter.NormalScores or ImageFilter.Bloom
                or ImageFilter.Ghosts or ImageFilter.BokehGather or ImageFilter.LocalTone or ImageFilter.Residual
                    or ImageFilter.KuwaharaQuadrants or ImageFilter.KuwaharaSectors or ImageFilter.EdgeResponse
                or ImageFilter.Canny or ImageFilter.Guided => [],
        }).Map(Lit);

    private static PixelPass Table(ReadOnlySpan<Vector4> lights, Transfer signal)
        => PixelPass.Table(lights).Map(straight => new PixelPass.Point(straight.Opaque, signal.Encode).WithAlpha(straight)).ThrowIfFail();

    private static PixelPass Table(ColorEncoding encoding, params ReadOnlySpan<Unicolour> colors) => Table([.. toSeq(colors.ToArray()).Map(encoding.Gamut.Linear)], encoding.Transfer);

    private static Seq<PixelPass> Summed(RampTable ramp, ColorEncoding encoding, WaveProfile profile, float duty = 0.5f) {
        PixelPass bins = new PixelPass.Kernel(
            new PixelKernel<Ramp_bins>(new Ramp_bins { profile = profile.Code, offset = ramp.Sampling.Offset, duty = duty }),
            [Table(ramp.Samples.AsSpan(), encoding.Transfer)], s_rampBins);
        PixelPass within = new PixelPass.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true));
        PixelPass totals = new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "ramp_totals"), [bins, within], s_rampBlocks);
        return [bins, within, totals, new PixelPass.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false))];
    }

    private static Fin<PixelTable> Texels(ReadOnlyMemory2D<float> values) {
        float[] texels = [.. values.Span];
        return PixelTable.Validated([.. texels.Select(static value => new Vector4(value, 0f, 0f, 0f))], values.Width);
    }

    private static (PixelPass Colors, Fin<PixelTable> Opacity) Ramped(RampTable ramp)
        => s_ramps.GetValue(ramp, static held => new(PixelPass.Table([.. held.Samples.Select(static sample => new Vector4(sample.AsVector3(), 1f))]).Map(colors => (
            colors,
            PixelTable.Row([.. held.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))]))).ThrowIfFail())).Value;

    private static Fin<PixelTable> Zones(Seq<ToneZone> zones)
        => Rows(zones.Bind(static zone => Seq(zone.Red, zone.Green, zone.Blue, zone.Master)).Map(static curve => curve switch {
            ZoneCurve.Identity identity => Seq(new Vector4((float)identity.Code, 0f, 0f, 0f), Vector4.Zero) + Knots(None),
            ZoneCurve.Forward forward => Seq(new Vector4((float)forward.Code, 0f, 0f, 0f), Vector4.Zero) + Knots(Some(forward.Knots)),
            ZoneCurve.Inverse inverse => Seq(new Vector4((float)inverse.Code, inverse.Anchor, inverse.Gain, 0f), Vector4.Zero) + Knots(Some(inverse.Knots)),
            ZoneCurve.Tailed tailed => Seq(new Vector4((float)tailed.Code, tailed.Below.Anchor, tailed.Below.Gain,
                0f), new Vector4(tailed.Start, tailed.Quadratic, tailed.Linear, tailed.Constant))
                + Knots(Some(tailed.Below.Knots)),
        }));

    private static Fin<PixelTable> Knotted(Seq<Option<CurveKnots>> curves) => Rows(curves.Map(Knots));

    private static Seq<Vector4> Knots(Option<CurveKnots> knots)
        => knots.Match(
            Some: static curve => new Vector4(curve.X.Length, curve.Period.IfNone(0f), curve.Period.IsSome ? 1f : 0f, 0f)
                .Cons(toSeq(Range(0, curve.X.Length)).Map(knot => new Vector4(curve.X[knot], curve.Y[knot], curve.Slopes[knot], 0f))),
            None: static () => Seq(Vector4.Zero));

    private static Fin<PixelTable> Rows(Seq<Seq<Vector4>> rows) {
        int width = rows.Map(static row => row.Count).Max(1);
        return PixelTable.Validated([.. rows.Bind(row => row + toSeq(Enumerable.Repeat(Vector4.Zero, width - row.Count)))], width);
    }

    // --- [PARAMETERS]

    private static (Aces_rendering Rendering, PixelPass Tables) Rendered(AcesRendering rendering)
        => s_aces.GetValue(rendering, static held => {
            Aces_rendering tables = AcesTables.Of(held);
            return new((tables, new PixelPass.Kernel(new PixelKernel<Aces_rendering>(tables), [], s_acesColumns)));
        }).Value;

    private static Monotonic_span_parameters Spanned(Option<CurveInversion> inversion, int channel)
        => inversion.Map(held => held.Channels[channel]).Map(static span => new Monotonic_span_parameters {
            rising = span.Rising.Flag,
            start = span.Start, end = span.End,
        }).IfNone(new Monotonic_span_parameters());

    private static Vector3 Directed(CdlStyle style, Vector3 factor) => style.Forward ? factor : Vector3.One / Vector3.MaxNumber(factor, new Vector3(0.01f));

    private static Hue_weight_parameters Qualified(HueRange range, GradingStyle style, Gamut working)
        => new() { center = range.Center, width = range.Width, softness = range.Softness, style = style.Parameters, luminance = working.Luminance };

    private static Vector3 Wheel(GradingRgbm wheel) => new Vector3(wheel.Red, wheel.Green, wheel.Blue) * wheel.Master;

    private static Dither_parameters Thresholded(ThresholdMap thresholds, Func<TextureBinding, metal_table_texture> bind)
        => new() {
            thresholds = thresholds switch {
                ThresholdMap.Rounding or ThresholdMap.WhiteNoise => new metal_table_texture(),
                ThresholdMap.Ordered ordered => bind(Texels(ordered.Thresholds)),
                ThresholdMap.BlueNoise => bind(ThresholdMap.BlueNoise.Texture),
            },
        };

    private static KernelDispatch Diffused(this KernelDispatch dispatch, DiffusionKernel diffusion)
        => dispatch with {
            Tile = Some(new MTLSize(32, 1, 1)),
            Block = ((int)Dither_tile.width, (int)Dither_tile.height),
            ThreadgroupMemory = Some((nuint)(int.Min(diffusion.Weights.Height, (int)Dither_tile.rows) * (int)Dither_tile.span * Unsafe.SizeOf<Vector3>())),
            WorkUnits = diffusion.Weights.Length,
        };

    private static Dither_parameters Diffused(DiffusionKernel diffusion, Func<TextureBinding, metal_table_texture> bind)
        => new() { weights = bind(Texels(diffusion.Weights)), offset = diffusion.Offset };

    private static metal_table_texture Read(ColorTransform.Photoreceptor receptor, FrameStatistic statistic, PixelPass input, Func<TextureBinding, metal_table_texture> bind)
        => receptor.Statistics.Find(read => ReferenceEquals(read, statistic)).Map(read => bind(Statistic(input, read, receptor.Working))).IfNone(new metal_table_texture());

    private static Parameters Adapted(ColorTransform.Photoreceptor receptor, PixelPass input)
        => Parameters.Of(bind => new Photoreceptor_parameters {
            intensity = receptor.Intensity, has_contrast = receptor.Contrast.IsSome.Flag, contrast = receptor.Contrast.IfNone(0f),
            light = receptor.Light, chromatic = receptor.Chromatic,
            luminance = receptor.Working.Luminance, log_mean = Read(receptor, FrameStatistic.LogMean, input, bind),
            log_maximum = Read(receptor, FrameStatistic.LogMaximum, input, bind),
            log_minimum = Read(receptor, FrameStatistic.LogMinimum, input, bind), mean_color = Read(receptor, FrameStatistic.MeanColor, input, bind),
        });

    private static Film_parameters Developed(ColorTransform.Film film)
        => new() {
            negative = Developed(film.Negative), print = Developed(film.Print), backlight = film.Backlight, print_scale = film.PrintScale,
            weights = film.Weights, black_point = film.BlackPoint, midtone_saturation = film.MidtoneSaturation, midtone_window = film.MidtoneWindow,
            exposure = film.Exposure, returned = film.Return,
        };

    private static Film_density_parameters Developed(FilmDensity film)
        => new() {
            fog = film.Fog, log_floor = film.LogFloor, inverse_latitude = film.InverseLatitude, toe = film.Toe, shoulder = film.Shoulder,
            toe_power = film.ToePower, shoulder_power = film.ShoulderPower, slope = film.Slope, density = film.Density,
        };

    private static Parameters Shaped(ColorTransform.ToneCurve curve, PixelPass input)
        => (curve.Shape, new Tone_curve_parameters { preserve_hue = curve.PreserveHue }, input) switch {
            (ToneCurveShape.Sigmoid sigmoid, var tone, _) => Parameters.Of(new Tone_curve_sigmoid_parameters {
                tone_curve = tone, white = sigmoid.White, offset = sigmoid.Offset, exponent = sigmoid.Exponent, skew = sigmoid.Skew, middle_gray = Metering.MiddleGray,
            }),
            (ToneCurveShape.Segmented segmented, var tone, _) => Parameters.Of(ParameterMaps.Map(segmented) with { tone_curve = tone }),
            (ToneCurveShape.Drago drago, var tone, var pass) => Parameters.Of(bind => {
                (metal_table_texture statistic, float white) = Leveled(drago.White, pass, bind);
                return new Tone_curve_drago_parameters { statistic = statistic, tone_curve = tone, white = white, bias = drago.Bias, scale = drago.Scale };
            }),
            (ToneCurveShape.Reinhard, var tone, _) => Parameters.Of(tone),
            (ToneCurveShape.ReinhardExtended extended, var tone, var pass) => Parameters.Of(bind => {
                (metal_table_texture statistic, float white) = Leveled(extended.White, pass, bind);
                return new Tone_curve_reinhard_extended_parameters { statistic = statistic, tone_curve = tone, white = white };
            }),
            (ToneCurveShape.Hable hable, var tone, var pass) => Parameters.Of(bind => {
                (metal_table_texture statistic, float white) = Leveled(hable.White, pass, bind);
                return new Tone_curve_hable_parameters {
                    statistic = statistic, tone_curve = tone, white = white, a = hable.A, b = hable.B, c = hable.C, d = hable.D, e = hable.E, f = hable.F,
                };
            }),
        };

    private static (metal_table_texture Statistic, float Value) Leveled(WhiteLevel level, PixelPass input, Func<TextureBinding, metal_table_texture> bind)
        => level switch {
            WhiteLevel.Fixed held => (default, held.Value),
            WhiteLevel.Measured measured => (bind(Statistic(input, measured.Statistic, measured.Working)), 0f),
        };

    private static PixelPass.Measured Statistic(PixelPass input, FrameStatistic statistic, Gamut working) => new(input, new Measurement.Luminance(statistic, working));

    // --- [FIELDS]

    private static Fin<Parameters> Fielded((Seq<metal_field_instruction_parameters> Steps, int Depth) program, Func<metal_field_program_parameters, Parameters> record)
        => Fault.Unless(program.Depth <= (int)metal_field_limit.stack, MetalReason.Overflow, (program.Depth, metal_field_limit.stack))
            .Map(_ => record(new metal_field_program_parameters {
                count = (uint)program.Steps.Count,
                depth = (uint)program.Depth,
            }).Record(program.Steps.Map(static step => Parameters.Of(step))));

    private static Fin<Work> Interpreted(
        ProceduralField field, (Seq<metal_field_instruction_parameters> Steps, int Depth) program, Func<metal_field_program_parameters, Parameters> record,
        long samples = 1L, Seq<PixelPass> inputs = default)
        => Fielded(program, record).Map<Work>(parameters => new Work.Kernel(parameters.Called(Named(field)) with { WorkUnits = samples * program.Steps.Count }, inputs));

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Joined(
        (Seq<metal_field_instruction_parameters> Steps, int Depth) under, (Seq<metal_field_instruction_parameters> Steps, int Depth) over, DistanceField node, float value)
        => ((under.Steps + over.Steps).Add(Operator(node, value)), int.Max(under.Depth, over.Depth + 1));

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Commuted(
        (Seq<metal_field_instruction_parameters> Steps, int Depth) first, (Seq<metal_field_instruction_parameters> Steps, int Depth) second, DistanceField node, float value)
        => second.Depth > first.Depth ? Joined(second, first, node, value) : Joined(first, second, node, value);

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Suffixed((Seq<metal_field_instruction_parameters> Steps, int Depth) under, DistanceField node)
        => (under.Steps.Add(Operator(node, 0f)), under.Depth);

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Postfix(DistanceField field, Matrix3x2 frame)
        => field switch {
            DistanceField.Empty empty => Leaf(empty, frame, Vector4.Zero, Vector4.Zero),
            DistanceField.Ellipse ellipse => Leaf(ellipse, frame, new Vector4(ellipse.Half, ellipse.Exponent, 0f), Vector4.Zero),
            DistanceField.Box box => Leaf(box, frame, new Vector4(box.Half, box.Roundness, 0f), Vector4.Zero),
            DistanceField.Polygon polygon => Leaf(polygon, frame, new Vector4(polygon.Half, polygon.Sides, polygon.Inset), new Vector4(polygon.Roundness, 0f, 0f, 0f)),
            DistanceField.Ring ring => Leaf(ring, frame, new Vector4(ring.Outline.Half, ring.Outline.Exponent, ring.Inset), Vector4.Zero),
            DistanceField.Cross cross => Leaf(cross, frame, new Vector4(cross.Half, cross.Inset, cross.Roundness), Vector4.Zero),
            DistanceField.Heart heart => Leaf(heart, frame, new Vector4(heart.Half, 0f, 0f), Vector4.Zero),
            DistanceField.Triangle triangle => Leaf(triangle, frame, new Vector4(triangle.Half, triangle.Apex, triangle.Roundness), Vector4.Zero),
            DistanceField.Capsule capsule => Leaf(capsule, frame, new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f)),
            DistanceField.Placed placed => Postfix(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians)),
            DistanceField.Inverted inverted => Suffixed(Postfix(inverted.Field, frame), inverted),
            DistanceField.Union union => Commuted(Postfix(union.First, frame), Postfix(union.Second, frame), union, union.Smoothing),
            DistanceField.Difference difference => Joined(Postfix(difference.First, frame), Postfix(difference.Second, frame), difference, difference.Smoothing),
            DistanceField.Intersection intersection => Commuted(Postfix(intersection.First, frame), Postfix(intersection.Second, frame), intersection, intersection.Smoothing),
            DistanceField.Morph morph => Joined(Postfix(morph.First, frame), Postfix(morph.Second, frame), morph, morph.Progress),
        };

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Leaf(DistanceField node, Matrix3x2 frame, Vector4 first, Vector4 second)
        => (Seq(new metal_field_instruction_parameters { code = node.Code, frame = frame, first = first, second = second }), 1);

    private static metal_field_instruction_parameters Operator(DistanceField node, float value) => new() { code = node.Code, frame = Matrix3x2.Identity, first = new Vector4(value, 0f, 0f, 0f) };

    // --- [CODES]

    internal static string Named(object value) => s_names(value.GetType());

    internal static string Named(object value, object variant) => s_variants((value.GetType(), variant.GetType()));
}
