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
            PositionalOperation.Pull pull => pull.Field switch {
                PullField.Illumination illumination => Parameters.Of(bind => new Pull_illumination_parameters {
                    color = bind(Lit(pull.Color)), lens = illumination.Lens.Parameters(), alpha = pull.Color.Linear.W, reach = illumination.Reach, highlights = pull.Highlights,
                }).Called(Named(pull, illumination)),
                PullField.Coverage coverage =>
                    from encoded in DistancePrograms.Encode(coverage.Field, Matrix3x2.Identity, program => Parameters.Of(bind => new Pull_coverage_parameters {
                        color = bind(Lit(pull.Color)), program = program, alpha = pull.Color.Linear.W, band = coverage.Band, highlights = pull.Highlights,
                    }))
                    select encoded.Record.Called(Named(pull, coverage)) with { WorkUnits = encoded.Instructions },
            },
            PositionalOperation.Matte matte => Parameters.Of(bind => new Matte_parameters { table = bind(matte.Table) }).Called(Named(matte)),
            PositionalOperation.WorldPosition world => Parameters.Of(new World_position_parameters { camera = world.Camera.Parameters(), axes = world.Axes }).Called(Named(world)),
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
                    })).Called(Named(noise)),
            PositionalOperation.Grain grain => Parameters.Of(bind => new Grain_parameters {
                draws = grain.Draws.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), sizes = grain.Sizes, seed = grain.Seed.Parameters(),
                mix = grain.Mix, luminance = grain.Working.Luminance, shadows = grain.Weights.Shadows, midtones = grain.Weights.Midtones,
                highlights = grain.Weights.Highlights, slopes = grain.Slopes, onset = grain.Onset,
                window = NoiseWindow(grain.Window),
            }).Called(Named(grain)),
            PositionalOperation.BrightPass bright => Parameters.Of(bright.Parameters()).Called(Named(bright)),
            PositionalOperation.DamageMarks damage => Parameters.Of(bind => new Damage_marks {
                specks = Spotted(damage.Specks, plane => bind(plane)), dirt = Spotted(damage.Dirt, plane => bind(plane)), blotches = Spotted(damage.Blotches, plane => bind(plane)),
                scratches = damage.Scratches.Parameters(), scratch_count = damage.ScratchCount, scratch_width = damage.ScratchWidth, scratch_drift = damage.ScratchDrift,
                scratch_run = damage.Run, wander = damage.Wander, opacity = damage.Opacity,
                hairs = damage.Hairs.Parameters(), hair_count = damage.HairCount, hair_width = damage.HairWidth, hair_length = damage.HairLength, gate = damage.Gate,
                hair_curl = damage.HairCurl, hair_drift = damage.HairDrift, strand_octaves = damage.CurlOctaves.Parameters(),
                window = damage.Window.Map(static window => new Vector4(window.Origin.X, window.Origin.Y, window.Extent.Width, window.Extent.Height)).IfNone(Vector4.Zero),
            }).Called(Named(damage)),
            PositionalOperation.FlickerGain flicker => Parameters.Of(new Flicker_gain {
                depth = flicker.Depth, position = flicker.Position, octaves = flicker.Flutter.Parameters(), seed = flicker.Seed.Parameters(),
            }).Called(Named(flicker)),
            PositionalOperation.VideoNoise tape => Parameters.Of(new Video_noise_parameters {
                level = new Vector2(tape.Luma, tape.Chroma), length = tape.Length, link = tape.Link, lines = tape.Lines, seed = tape.Seed.Parameters(),
            }).Called(Named(tape)),
            PositionalOperation.Raster raster => Parameters.Of(new Raster_parameters {
                lines = raster.Lines, interlaced = raster.Interlaced.Flag, count = raster.Count, beam = raster.Beam,
                mask = raster.Mask.Parameters(), pitch = (float)raster.Pitch, strength = raster.Strength, depth = (float)raster.Depth,
                misalignment = raster.Misalignment, fade = raster.Fade, sweep = raster.Sweep,
            }).Called(Named(raster)),
            PositionalOperation.Snow snow => Parameters.Of(bind => snow.Parameters(snow.Density.Parameters(plane => bind(plane)))).Called(Named(snow)),
            PositionalOperation.CrossColor cross => Parameters.Of(bind => new Cross_color_parameters {
                lowpass = bind(cross.Lowpass), subcarrier = (float)cross.Standard.Subcarrier,
                phase = (float)double.Ieee754Remainder(cross.Standard.Cycles * cross.Count * cross.Standard.Lines, 1d),
                advance = (float)double.Ieee754Remainder(cross.Standard.Cycles, 1d),
                lines = cross.Lines, alternates = cross.Standard.Alternates.Flag, odd = long.IsOddInteger(cross.Count * cross.Standard.Lines).Flag, amount = cross.Amount,
            }).Called(Named(cross)),
            PositionalOperation.Channels channels => Parameters.Of(bind => new Channels_parameters {
                source = bind(channels.Source), red = channels.Red.Code(), green = channels.Green.Code(), blue = channels.Blue.Code(), alpha = channels.Alpha.Code(),
            }).Called(Named(channels)),
            PositionalOperation.Opaque opaque => Parameters.NoArguments.Called(Named(opaque)),
            PositionalOperation.Unpremultiply => Unpremultiply,
            PositionalOperation.Premultiply => Premultiply,
            PositionalOperation.EdgeSource edge => (edge.Source is EdgeSource.Luma luma
                    ? Parameters.Of(new Edge_source_luma_parameters { luminance = luma.Working.Luminance }) : Parameters.NoArguments)
                .Called(Named(edge, edge.Source)),
            PositionalOperation.BokehDepth depth => Parameters.Of(bind => {
                float focus = (float)depth.FocusDistance;
                return new Bokeh_depth_parameters {
                    focus_distance = focus, focus_distance_residual = (float)(depth.FocusDistance - focus),
                    radius_scale = depth.Scale.Parameters(plane => bind(plane)), cap = (float)depth.Cap,
                };
            }).Called(Named(depth)),
            PositionalOperation.Reciprocal reciprocal => Parameters.NoArguments.Called(Named(reciprocal)),
        };

    // --- [KERNELS]

    internal static KernelDispatch Kernel(PixelKernel kernel)
        => new(kernel.Library, kernel.Entry, new Parameters([.. kernel.Parameters.Span], kernel.Planes
            .Map(static held => (held.Offset, (TextureBinding)held.Plane)))) {
            WorkUnits = kernel.Taps,
            Block = kernel.Block.Map(static size => (size.Width, size.Height)).IfNone((1, 1)),
            SupportsRegions = kernel.Library == typeof(ShaderCalls).Assembly || kernel.SupportsRegions,
        };

    internal static Work.Kernel Kernel(PixelKernel kernel, Seq<PixelPass> arguments) => new(Kernel(kernel), arguments, kernel.Tables);

    internal static KernelDispatch Kernel<T>(T record, long taps) where T : unmanaged
        => Parameters.Of(record).Called<T>(s_names(typeof(T)), taps);

    private static Work.Kernel Dispatch<T>(T record, Seq<PixelPass> arguments, long taps = 1L, Seq<PixelTable> tables = default) where T : unmanaged
        => new(Kernel(record, taps), arguments, tables);

    private static Work.Kernel Dispatch<T>(Func<Func<PixelPass, metal_table_texture>, T> record, Seq<PixelPass> arguments, long taps = 1L, Seq<PixelTable> tables = default) where T : unmanaged
        => Dispatch<T>(Parameters.Of(bind => record(plane => bind(plane))), arguments, taps, tables);

    private static Work.Kernel Dispatch<T>(Parameters parameters, Seq<PixelPass> arguments, long taps, Seq<PixelTable> tables) where T : unmanaged
        => new(parameters.Called<T>(s_names(typeof(T)), taps), arguments, tables);

    // --- [QUANTIZATION]

    internal static KernelDispatch Uniform(QuantizationScheme.Uniform uniform)
        => Dithered(uniform, uniform.Method, uniform.Period, dither => new Uniform_parameters {
            max_code = uniform.Levels.MaxCode, amount = uniform.Amount, dither = dither,
        });

    internal static KernelDispatch Posterized(QuantizationScheme.Posterized posterized)
        => Parameters.Of(bind => new Posterized_parameters {
            max_code = posterized.Levels.MaxCode, amount = posterized.Amount, preserve_hue = posterized.PreserveHue, cell = posterized.Cell,
            thresholds = Thresholds(ThresholdMap.Bayer8, bind),
        }).Called(Named(posterized));

    internal static Option<KernelDispatch> Palette(QuantizationScheme.Palette palette)
        => palette.Strength is 0f || palette.Method.Pattern.Match(Left: static thresholds => thresholds is ThresholdMap.Rounding, Right: static _ => false)
            ? None
            : Some(Dithered(palette, palette.Method, palette.Period, dither => new Palette_parameters { strength = palette.Strength, dither = dither }));

    private static KernelDispatch Dithered<T>(QuantizationScheme operation, Dither method, uint period, Func<Dither_parameters, T> record) where T : unmanaged
        => method.Pattern.Match(
            Left: thresholds => Parameters.Of(bind => record(new Dither_parameters { thresholds = Thresholds(thresholds, bind), period = period }))
                .Called(Named(operation, thresholds)),
            Right: diffusion => {
                Parameters parameters = Parameters.Of(bind => record(new Dither_parameters { weights = bind(Texels(diffusion.Weights)), offset = diffusion.Offset }));
                return parameters.Called(Named(operation, diffusion)) with {
                    GroupLimit = Some(new MTLSize((nint)Dither_tile.rows, 1, 1)),
                    Block = ((int)Dither_tile.width, (int)Dither_tile.height),
                    ThreadgroupMemory = Some((nuint)(int.Min(diffusion.Weights.Height, (int)Dither_tile.rows) * (int)Dither_tile.span * Unsafe.SizeOf<Vector3>())),
                    WorkUnits = (long)Dither_tile.width * (long)Dither_tile.height * diffusion.Weights.Length,
                };
            });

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
        }))).Called(Named(composited)) with { WorkUnits = 1L + composited.Masks.Count };

    private static metal_noise_window NoiseWindow(Option<(PixelExtent Extent, Point Origin)> window)
        => window.Map(static region => new metal_noise_window {
            start = new Vector2(region.Origin.X - region.Extent.Width * 0.5f, region.Origin.Y - region.Extent.Height * 0.5f),
            short_side = region.Extent.ShortSide,
        }).IfNone(default(metal_noise_window));

    // --- [GENERATED]

    internal static Fin<Work> Generated(PixelPass.Generated generated)
        => (generated.Field switch {
            Enhancement filter => Encode(filter, generated.Extent),
            Reprojection projected => Encode(projected, generated.Extent),
            Finishing.Debanding deband => Dispatch(new Deband {
                radius = deband.Radius,
                threshold = deband.Threshold,
                dither = deband.Dither,
            }, [deband.Picture], taps: 5),
            Finishing.Antialiasing edges => Dispatch(new Antialias {
                luminance = edges.Luminance,
                threshold = edges.Threshold,
                search = (uint)edges.Search,
                encoded = edges.Encoded.Flag,
            }, [edges.Picture, edges.Protection.IfNone(s_clear)], taps: 7L + 4L * edges.Search),
            Finishing.EncodeGain encode => EncodeGain(encode),
            Finishing.DecodeGain decode => DecodeGain(decode),
            Finishing.Leak leak => Dispatch(new Light_leak {
                color = leak.Color,
                light = new() {
                    angle = (float)double.Ieee754Remainder(leak.Settings.Angle.Radians, double.Tau),
                    time = leak.Time, exposure = leak.Exposure, seed = leak.Settings.Seed, falloff = leak.Settings.Falloff,
                    spread = leak.Settings.Spread, drift = leak.Settings.Drift, lobes = leak.Settings.Lobes,
                },
            }, [], taps: leak.Settings.Lobes),
            Finishing.Engraving engraving => Dispatch(new Engraving {
                angles = engraving.Angles,
                spacing = engraving.Spacing,
                bend = engraving.Bend,
                relief = engraving.Relief.Map(static map => map.Kind.Map(height: 1u, normal: 2u)).IfNone(0u),
            }, [engraving.Picture, engraving.Palette, engraving.Relief.Map(static map => map.Picture).IfNone(s_clear)]),
            Drafting drawing => Encode(drawing),
            Shading shade => Encode(shade, generated.Extent),
            Matching match => Encode(match, generated.Extent),
            ProceduralField.Fog fog =>
                from noise in fog.Variation is 0f ? default(metal_noise_source_parameters) : fog.Source.Parameters(fog.Time)
                select (Work)Dispatch(bind => new Fog_layer {
                    density = fog.Density.Parameters(bind), falloff = fog.Falloff, up = fog.Up, sun = fog.Sun, glow = fog.Glow, forward = fog.Forward,
                    lens = fog.Lens.Parameters(), noise = noise, frame = fog.Frame, seed = fog.Seed.Parameters(),
                    start = fog.Extinction.Start, extinction = 1f / fog.Extinction.AttenuationLength,
                    cutoff = fog.Extinction.Cutoff.IfNone(float.PositiveInfinity), variation = fog.Variation,
                }, [Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer), fog.Depth], taps: 1L + (long)float.Ceiling(noise.octaves.detail)),
            ProceduralField.Starfield { Settings: var sky } starfield =>
                from valid in Fault.Unless(
                    sky is {
                        NebulaPower: >= 0f and < float.PositiveInfinity, NebulaAlignment: >= 0f and <= 1f, DustAlignment: >= 0f and <= 1f,
                        SpikeWidth: >= 0f and < float.PositiveInfinity,
                    }
                    && Vector3.AllWhereAllBitsSet(Vector3.GreaterThanOrEqual(sky.Extinction, Vector3.Zero) & Vector3.IsFinite(sky.Extinction))
                    && Vector4.AllWhereAllBitsSet(Vector4.IsFinite(new Vector4(sky.DustBand, sky.SizeVariationStops, sky.BrightnessVariationStops)))
                    && sky.PlacementJitter.ForAll(static jitter => jitter is >= 0f and <= 1f) && double.IsFinite(sky.SpikeRotation.Radians),
                    ImagingReason.Range, sky)
                from nebula in sky.UsesNebulaNoise ? sky.Nebula.Parameters(starfield.Stars.Time) : default(metal_noise_source_parameters)
                from dust in (sky.Dust > 0f ? sky.DustNoise : default).Traverse(source => source.Parameters(starfield.Stars.Time)).As()
                select (Work)Dispatch(bind => new Starfield_layer {
                    stars = new metal_star_parameters {
                        elements = Scattering(starfield.Stars, bind), streak = starfield.Streak, flight = starfield.Flight, halo = sky.Halo, spikes = sky.Spikes,
                        points = sky.Points, twinkle = sky.Twinkle, rate = sky.TwinkleRate,
                    },
                    nebula = nebula, frame = starfield.Frame, within = starfield.Shares, star_colors = (uint)starfield.StarColors.Samples.Length,
                    nebula_density = sky.NebulaDensity, nebula_gain = Gain(sky.NebulaExposure), dust = sky.Dust, dimming = 1f - float.Exp2(sky.SkyExposure),
                    dust_noise = dust.IfNone(nebula), nebula_mask = starfield.NebulaMask.Map(bind).IfNone(default(metal_table_texture)),
                    dust_mask = starfield.DustMask.Map(bind).IfNone(default(metal_table_texture)), dust_band = sky.DustBand,
                    extinction = sky.Extinction, nebula_power = sky.NebulaPower, nebula_alignment = sky.NebulaAlignment, dust_alignment = sky.DustAlignment,
                    variation = Vector2.Abs(new Vector2(sky.SizeVariationStops, sky.BrightnessVariationStops)), jitter = sky.PlacementJitter.IfNone(-1f),
                    spike_rotation = (float)double.Ieee754Remainder(sky.SpikeRotation.Radians, double.Tau), spike_width = sky.SpikeWidth,
                }, [Table([.. starfield.StarColors.Samples, .. starfield.NebulaColors.Samples], starfield.Encoding.Transfer)], taps: 4L * starfield.Stars.Levels),
            ProceduralField.SkyProfile profile => Fault.Unless(profile.Band is > 0f and <= 1f, ImagingReason.Range, profile.Band)
                .Map<Work>(_ => WholeSurface(Parameters.Of(new Sky_profile { band = profile.Band }), Named(profile),
                    generated.Extent, [profile.Input], 2560L)),
            ProceduralField.SkyKey sky => SkyMatte(sky, generated.Extent),
            ProceduralField.LevelKey level => Fault.Unless(level.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, level.Softness)
                .Map<Work>(_ => Dispatch(new Level_key {
                    luminance = level.Channel is EdgeSource.Luma luma ? luma.Working.Luminance : Vector3.Zero,
                    low = level.Levels.Low, high = level.Levels.High, softness = level.Softness,
                    channel = level.Channel.Code(),
                }, [level.Input])),
            ProceduralField.GeometryKey geometry => Fault.Unless(float.IsFinite(geometry.Low) && float.IsFinite(geometry.High), ImagingReason.Range, (geometry.Low, geometry.High))
                .Map<Work>(_ => Dispatch(new Geometry_key {
                    axis = geometry.Axis.IfNone(Vector3.Zero), low = geometry.Low, high = geometry.High,
                    kind = (geometry.Axis.IsSome, geometry.Depth.IsSome) switch {
                        (false, _) => Geometry_key_code.distance,
                        (true, true) => Geometry_key_code.elevation,
                        (true, false) => Geometry_key_code.facing,
                    },
                }, [geometry.Guide, geometry.Depth.IfNone(geometry.Guide)])),
            ProceduralField.Peaks peaks => Dispatch(new Peak_key { luminance = peaks.Working.Luminance, stops = peaks.Stops, within = peaks.Within },
                [peaks.Input, peaks.Finest, peaks.Fine, peaks.Coarse, peaks.Coarsest, peaks.Brightest]),
            ProceduralField.CellMeans means => new Work.Kernel(Parameters.NoArguments.Called(Named(means)), [means.Input]),
            ProceduralField.MosaicCells mosaic =>
                from means in ProceduralField.CellMeans.Fit(mosaic.Input, generated.Extent, mosaic.Cell, mosaic.Cell)
                select (Work)new Work.Kernel(
                    Parameters.Of(new Mosaic_finish { grout = mosaic.Grout, bevel = mosaic.Bevel, light = mosaic.Light }).Called(Named(mosaic)),
                    [mosaic.Input, means, Table(mosaic.Encoding, mosaic.GroutColor)]),
            ProceduralField.MosaicSites mosaic => Sites(mosaic, generated.Extent),
            ProceduralField.Halftone halftone => Dispatch(new Halftone_plates {
                cyan = halftone.Cyan.Frame(halftone.Pitch), magenta = halftone.Magenta.Frame(halftone.Pitch),
                yellow = halftone.Yellow.Frame(halftone.Pitch), key = halftone.Key.Frame(halftone.Pitch),
                luminance = halftone.Encoding.Gamut.Luminance, cross_onset = halftone.CrossOnset, spot = halftone.Spot.Code(), separation = halftone.Separation.Map(
                    mono: Separation_code.mono, process: Separation_code.process),
                dot_gain = halftone.DotGain, black_replacement = halftone.BlackReplacement, ink_limit = halftone.InkLimit, ink_gamma = halftone.InkGamma,
                center_offset = halftone.CenterOffset,
            },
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
                select (Work)Dispatch(
                    bind => new Glyph_tiles {
                        luminance = tiles.Encoding.Gamut.Luminance, coloring = tiles.Coloring.Map(input: Glyph_coloring_code.input, text: Glyph_coloring_code.text, perCell: Glyph_coloring_code.per_cell),
                        saturation = tiles.Saturation, jitter = tiles.Jitter, side = (uint)tiles.Atlas.Side,
                        seed = tiles.Seed.Parameters(), alignment = tiles.FollowEdges > 0f ? bind(alignment) : default,
                    },
                    [
                        tiles.Input, atlas, means, new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "glyph_ranks"), [atlasMeans], ranks),
                        Table(tiles.Encoding, tiles.Text, tiles.Background),
                    ]),
            ProceduralField.DepthMeters depth => Dispatch(new Depth_meters { meters = depth.Meters }, [depth.Distances]),
            ProceduralField.UnitNormals normals => new Work.Kernel(Parameters.NoArguments.Called(Named(normals)), [normals.Sums]),
            ProceduralField.ReferenceScene scene =>
                from table in PixelTable.Row([.. scene.Highlights.Bind(static highlight => Seq(new Vector4(highlight.Center,
                    highlight.Sharpness, highlight.Intensity), new Vector4(highlight.Color, 0f))), Vector4.Zero])
                select (Work)Dispatch(scene.Lighting.Parameters(), [], taps: table.Width, tables: [table]),
            ProceduralField.Flare flare =>
                from visible in Visible(flare, generated.Extent)
                let ramps = Seq<(RampTable Colors, Func<Flare_spectra, Flare_ramp, Flare_spectra> Place)>(
                    (flare.HotspotColors, static (held, ramp) => held with { hotspot = ramp }),
                    (flare.StarburstColors, static (held, ramp) => held with { starburst = ramp }),
                    (flare.BarColors, static (held, ramp) => held with { bar = ramp }),
                    (flare.RingColors, static (held, ramp) => held with { ring = ramp }),
                    (flare.GhostColors, static (held, ramp) => held with { ghosts = ramp }))
                let bar = double.SinCos(flare.BarAngle.Radians)
                select (Work)Dispatch(new Flare_layer {
                    anchor = Anchored(flare.Anchor), streaks = flare.Streaks.Parameters(),
                    iris = flare.Aperture.Parameters(), field = flare.Field.Parameters(), draws = flare.Draws.Parameters(),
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
                },
                [
                    Table([.. ramps.Bind(static row => toSeq(row.Colors.Samples))], flare.Encoding.Transfer),
                    visible,
                ], taps: flare.GhostExposure.IsSome ? 1L + int.Max(flare.GhostCount, 0) : 1L),
            ProceduralField.Rays rays => Marched(rays, generated.Extent),
            ProceduralField.Normals normals => new Work.Kernel(NormalDispatch(normals)),
            ProceduralField.Tiled tiled => new Work.Kernel(Parameters.Of(bind => new metal_tiled_parameters {
                tile = bind(tiled.Tile), frame = tiled.Frame, has_seed = tiled.Seed.IsSome.Flag,
                seed = tiled.Seed.Map(static seed => seed.Parameters()).IfNone(new metal_seed_parameters()),
            }).Called(Named(tiled))),
            ProceduralField.Spectral spectral => new Work.Speckled(spectral, generated.Extent),
            ProceduralField.Distance distance => Interpreted(distance, distance.Field, distance.Frame, static header => Parameters.Of(header)),
            ProceduralField.ScatterCoverage scattered => new Work.Kernel(Parameters.Of(bind => new metal_scatter_coverage_parameters {
                scatter = Scattering(scattered.Elements, plane => bind(plane)), softness = scattered.Softness,
            }).Called(Named(scattered)) with { WorkUnits = 9L * scattered.Elements.Levels }),
            ProceduralField.Focus focus => Interpreted(focus, focus.Region, focus.Frame, header =>
                Parameters.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap })),
            ProceduralField.Spread spread => spread.Function switch {
                PointSpread.Veiling veiling => new Work.Veiled(spread, veiling, generated.Extent),
                PointSpread.Diffraction diffraction => new Work.Diffracted(diffraction, generated.Extent),
                PointSpread.Bokeh bokeh => new Work.Kernel(
                    Parameters.Of(new metal_spread_bokeh_parameters {
                        iris = bokeh.Iris.Parameters(), fringe = (float)bokeh.Fringe,
                        radii = bokeh.Radii,
                    }).Called(Named(spread, bokeh))),
            },
            ProceduralField.Surface surface => (surface.Glass, new Surface_parameters { scale = surface.Scale, seed = surface.Seed.Parameters() }) switch {
                (GlassSurface.Raindrops rain, _) => surface.Drops.ToFin(Fault.Of(MetalReason.Missing, rain))
                .Map<Work>(placed => new Work.Kernel(Parameters.Of(bind => new Surface_raindrops_parameters {
                    elements = Scattering(placed, plane => bind(plane)), variation = rain.Variation, softness = rain.Softness, lens = rain.Lens,
                    trails = rain.Trails, direction = (float)rain.Direction.Radians, length = rain.Length,
                }).Called(Named(surface, rain)) with { WorkUnits = 9L * placed.Levels })),
                (GlassSurface.Frosted frosted, var header) => new Work.Kernel(
                    Parameters.Of(new Surface_frosted_parameters { surface = header, octaves = frosted.Octaves.Parameters() }).Called(Named(surface, frosted))),
                (GlassSurface.Blocks or GlassSurface.Canvas or GlassSurface.TinyLens, var header) => new Work.Kernel(Parameters.Of(header).Called(Named(surface, surface.Glass))),
            },
            ProceduralField.Glyphs glyphs => Fault.Unless(generated.Extent == glyphs.Extent, MetalReason.Mismatch, (generated.Extent, glyphs.Extent))
                .Map<Work>(_ => new Work.Glyphs(glyphs)),
            ProceduralField.Noise noise => noise.Source.Parameters(noise.Time, noise.FourthCoordinate).Map<Work>(source => new Work.Kernel(
                Parameters.Of(new metal_noise_parameters {
                    source = source, frame = noise.Frame, seed = noise.Seed.Parameters(), fourth_coordinate = noise.FourthCoordinate,
                }).Called(Named(noise)))),
            ProceduralField.STMap stMap => WarpMaps.Encode(stMap),
            ProceduralField.NoiseLayer layer =>
                from noise in layer.Source.Parameters(layer.Time)
                from warp in layer.Warp is 0f ? default(metal_noise_source_parameters) : (layer.Source with { Basis = layer.WarpBasis }).Parameters(layer.Time)
                let vortex = layer.Vortex.IfNone(VortexField.Default)
                select (Work)Dispatch(
                    bind => new Noise_layer {
                        noise = noise, warp_basis = warp,
                        frame = layer.Frame, seed = layer.Seed.Parameters(), colors = (uint)layer.Colors.Samples.Length,
                        warp = layer.Warp, has_vortex_shape = layer.Vortex.IsSome.Flag,
                        arms = vortex.Arms, twist = (float)vortex.Twist.Revolutions, radius = vortex.Radius, tunnel = vortex.Tunnel, turns = vortex.Turns(layer.Time),
                        envelope_reciprocal = layer.Envelope.Map(static envelope => Vector2.One / new Vector2(envelope.Width, envelope.Height)).IfNone(Vector2.Zero),
                        has_extinction = layer.Extinction.IsSome.Flag, extinction = layer.Extinction.IfNone(0f), contrast = layer.Contrast,
                        flame = layer.Flame.Map(static flame => new Vector2(flame.Width, flame.Height)).IfNone(Vector2.Zero), lean = layer.Lean, flicker = layer.Flicker,
                        lighting = layer.Lighting, shadow = layer.Shadow, bank = layer.Bank, within = layer.Shares,
                        sparks = layer.Sparks.Map(scatter => Scattering(scatter, bind)).IfNone(default(metal_scatter_parameters)),
                        leaks = layer.Leaks.Map(scatter => Scattering(scatter, bind)).IfNone(default(metal_scatter_parameters)),
                    },
                    [Table([.. layer.Colors.Samples, .. layer.Glow.ToSeq().Bind(static ramp => toSeq(ramp.Samples))], layer.Encoding.Transfer)]),
            ProceduralField.Particles particles => Particled(particles, generated.Extent),
            ProceduralField.RampGradient gradient => Dispatch(
                new Ramp_gradient {
                    frame = gradient.Frame, extent = gradient.Extent, kind = gradient.Kind.Map(
                        linear: Gradient_kind_code.linear, radial: Gradient_kind_code.radial, angular: Gradient_kind_code.angular, box: Gradient_kind_code.box),
                },
                Summed(gradient.Colors, gradient.Encoding, WaveProfile.Saw)),
            ProceduralField.Stripes stripes => Striped(stripes),
            ProceduralField.CornerColors corners => new Work.Kernel(
                Parameters.Of(corners.Ease).Called(Named(corners)), [Table(corners.Encoding, corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft)]),
            ProceduralField.ColorFieldLayer field => Dispatch(new Color_field_layer {
                falloff = field.Falloff, grain = field.Grain,
                hue = field.Hue, seed = field.Seed.Parameters(),
            }, [field.Points]),
            ProceduralField.Grid grid => Dispatch(new Grid_layer {
                frame = grid.Frame, seed = grid.Seed.Parameters(), pattern = grid.Pattern.Map(
                    lines: Grid_pattern_code.lines, checker: Grid_pattern_code.checker, brick: Grid_pattern_code.brick, dots: Grid_pattern_code.dots,
                    hexagon: Grid_pattern_code.hexagon, triangle: Grid_pattern_code.triangle), row_height = grid.Lattice.RowHeight,
                brick_width = grid.Lattice.BrickWidth, offset = grid.Lattice.Offset,
                offset_frequency = grid.Lattice.OffsetFrequency, squash = grid.Lattice.Squash,
                squash_frequency = grid.Lattice.SquashFrequency, mortar_size = grid.Lattice.MortarSize,
                band = grid.Lattice.Band, color_spread = grid.ColorSpread,
            },
                [Table(grid.Encoding, grid.Line, grid.Cell, grid.Alternate)]),
            ProceduralField.ShapeLayer shape => Dispatch(new Shape_layer {
                frame = shape.Frame, gate = shape.EdgeNoise.Parameters(), seed = shape.Seed.Parameters(), band = shape.Band,
                outline_offset = shape.OutlineOffset, outline_width = shape.OutlineWidth,
                roughness = shape.Roughness, inverted = shape.Inverted.Flag, roughness_frequency = shape.RoughnessFrequency,
            },
                [shape.Distances, Table(shape.Encoding, [.. shape.Outline.Cons(shape.Fill.ToSeq())])]),
            ProceduralField.ShapeCopies copies => Interpreted(copies, copies.Field, Matrix3x2.Identity,
                    program => Parameters.Of(bind => new Shape_copies {
                        program = program, elements = Scattering(copies.Elements, plane => bind(plane)),
                        radius = copies.Radius, turn = copies.Turn, size_spread = copies.SizeSpread,
                        style = new Shape_layer {
                            frame = Matrix3x2.Identity, gate = copies.EdgeNoise.Parameters(), seed = copies.Seed.Parameters(), band = copies.Band,
                            outline_offset = copies.OutlineOffset, outline_width = copies.OutlineWidth, roughness = copies.Roughness,
                            inverted = copies.Inverted.Flag, roughness_frequency = copies.RoughnessFrequency,
                        },
                    }), 9L * copies.Elements.Levels, [Table(copies.Encoding, [.. copies.Outline.Cons(copies.Fill.ToSeq())])]),
            ProceduralField.Bolt bolt =>
                from paths in PixelExtent.Validated((1 << ProceduralField.Bolt.Levels) + 1, int.CreateSaturating(1L + bolt.Branches))
                select (Work)Dispatch(new Bolt_field {
                    frame = bolt.Frame, gain = Gain(bolt.Glow),
                    reach = bolt.GlowReach,
                }, [new PixelPass.Kernel(new PixelKernel<Bolt_path>(bolt.Parameters()), [], paths)], taps: (long)paths.Width * paths.Height),
            ProceduralField.GlitchOffsets offsets => Dispatch(bind => offsets.Parameters(Scattering(offsets.Blocks, bind)), []),
            ProceduralField.GlitchCorruption corruption => Dispatch(bind => corruption.Parameters(Scattering(corruption.Blocks, bind)), [corruption.Planes]),
            ProceduralField.VideoSync sync =>
                from table in PixelTable.Row(sync.JitterTaps.IsDefault ? [] : [.. sync.JitterTaps.Select(static tap => new Vector4((float)tap, 0f, 0f, 0f))])
                select (Work)Dispatch(sync.Parameters(), [], taps: table.Width, tables: [table]),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    internal static KernelDispatch NormalDispatch(ProceduralField.Normals normals)
        => Parameters.Of(new metal_normals_parameters {
            seed = normals.Seed.Parameters(),
            has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0),
        }).Called(Named(normals));

    private static Work.Kernel Marched(ProceduralField.Rays rays, PixelExtent extent) {
        Anchor_parameters anchor = Anchored(rays.Anchor);
        PixelPass light = rays.Occluders.Map<PixelPass>(depth =>
            new PixelPass.Kernel(new PixelKernel<Ray_occlusion>(new Ray_occlusion { anchor = anchor }), [rays.Light, depth], extent)).IfNone(rays.Light);
        return Dispatch(new Ray_march {
            anchor = anchor, seed = rays.Seed.Parameters(), reach = rays.Reach, jitter = rays.Jitter,
            gain = rays.Strength, falloff = rays.Falloff, samples = (uint)rays.Samples,
        }, [light, Table(rays.Encoding, rays.Tint)], taps: rays.Samples);
    }

    private static Fin<Work> Sites(ProceduralField.MosaicSites mosaic, PixelExtent extent) {
        Mosaic_sites parameters = new() {
            pitch = mosaic.Pitch, cells = mosaic.Sites.Parameters(), seed = mosaic.Seed.Parameters(),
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
        return means.Map<Work>(average => Dispatch(parameters, [mosaic.Input, average, Table(mosaic.Encoding, mosaic.GroutColor)]));
    }

    private static Work.Kernel Striped(ProceduralField.Stripes stripes) {
        (double sine, double cosine) = double.SinCos(stripes.Bend.Radians);
        return Dispatch(
            new Stripe_layer {
                frame = stripes.Frame, bend = new Vector2((float)cosine, (float)sine), wavelength = stripes.Wavelength, start = stripes.Start, radial = stripes.Radial,
            },
            Summed(stripes.Colors, stripes.Encoding, stripes.Profile, stripes.Duty));
    }

    private static Fin<Work> Particled(ProceduralField.Particles particles, PixelExtent extent) {
        Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> lattices = particles.Lattices(extent);
        return from motes in PixelExtent.Validated(int.CreateSaturating(lattices.Sum(static held => (double)held.Window.Z * held.Window.W)),
            (extent.Height - 1) / ProceduralField.Particles.Band + 1)
               from lattice in PixelTable.Row(lattices.Bind(static held => Seq(held.Window, held.Travel, held.Slice)).AsSpan())
               from nodes in PixelTable.Row([.. particles.Nodes.Map(static node => new Vector4(node, 0f, 0f))])
               from quadrature in Quadrature
               from block in PixelExtent.Validated(1, 5)
               from planes in PixelExtent.Validated(motes.Width, block.Height * motes.Height)
               let field = new PixelPass.Kernel(Parameters.Bound(
                   (Func<PixelPass, metal_table_texture> bind) => new Dust_field { particles = Layered(bind), width = (uint)extent.Width, height = (uint)extent.Height },
                   (value, reads) => new PixelKernel<Dust_field>(value) { Taps = lattices.Count, Block = Some(block), Tables = [lattice], Planes = reads }), [], planes)
               let bounds = new PixelPass.Filtered(field, new ImageFilter.Crop(new Rectangle(0, 0, motes.Width, motes.Height)))
               select (Work)Dispatch(Layered,
                   [
                       new PixelPass.Sorted(bounds, s_descending),
                       Table([.. particles.Colors.Samples, .. particles.Coating.Samples, .. particles.Glow.Samples], particles.Encoding.Transfer),
                       field,
                   ], taps: long.Max(16L, motes.Width / 32L) * (nodes.Width + 1L), tables: [nodes, quadrature]);

        Particle_layer Layered(Func<PixelPass, metal_table_texture> bind)
            => new() {
                wind = particles.Wind.Parameters(), glint = s_glint, elements = Scattering(particles.Elements, bind),
                scene = particles.Scene.Map(held => bind(held.Depth)).IfNone(default(metal_table_texture)), disc = particles.Aperture.Parameters(), velocity = particles.Velocity,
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
            LightAnchor.Projected projected => new Anchor_parameters { camera = projected.Camera.Parameters(), target = projected.Target, projected = 1u },
        };

    private static float Gain(Option<float> exposure) => exposure.Map(static held => float.Exp2(held)).IfNone(0f);

    private static Spot_parameters Spotted(SpotMarks spots, Func<PixelPass, metal_table_texture> bind)
        => new() { elements = Scattering(spots.Elements, bind), mark = spots.Mark.Parameters(), softness = spots.Softness };

    // --- [VARIATION]

    private static metal_scatter_parameters Scattering(PointScatter scatter, Func<PixelPass, metal_table_texture> bind)
        => new() {
            density = scatter.Density.Parameters(bind), size = scatter.Size.Parameters(bind),
            gain = scatter.Gain.Parameters(bind), seed = scatter.Seed.Parameters(), spacing = scatter.Spacing,
            evenness = scatter.Evenness, growth = scatter.Growth, rise = scatter.Rise, lifetime = (float)scatter.Lifetime,
            onset = scatter.Onset, time = (float)scatter.Time, zoom = scatter.Zoom,
            parallax = scatter.Parallax, fade = scatter.Fade, levels = (uint)scatter.Levels, flying = scatter.Flying.Flag, travel = scatter.Travel,
        };

    // --- [TABLES]

    private static readonly ConditionalWeakTable<SignalLight, PixelPass> s_lights = [];
    private static readonly PixelExtent s_texel = PixelExtent.Validated(1, 1).ThrowIfFail();
    private static readonly PixelExtent s_rampBins = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelExtent s_rampBlocks = PixelExtent.Validated(8, 8).ThrowIfFail();
    private static readonly PixelPass s_seen =
        PixelPass.Table([new Vector4(1f, 0f, 0f, 1f)]).ThrowIfFail();
    internal static Fin<PixelTable> Quadrature { get; } = PixelTable.Row([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))]);
    private static readonly SortOrder s_descending = SortOrder.Keyed.Validated(0, @descending: true).ThrowIfFail();
    private static readonly metal_noise_source_parameters s_glint =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, NoiseBasis.Perlin.Plain.Noise.Octaves, 0f, Fractal.Fbm, 0f, 1f)).Parameters();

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
            new PixelKernel<Ramp_bins>(new Ramp_bins { profile = profile.Code(), offset = ramp.Sampling.Offset, duty = duty }),
            [Table(ramp.Samples.AsSpan(), encoding.Transfer)], s_rampBins);
        PixelPass within = new PixelPass.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true));
        PixelPass totals = new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "ramp_totals"), [bins, within], s_rampBlocks);
        return [bins, within, totals, new PixelPass.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false))];
    }

    private static Fin<PixelTable> Texels(ReadOnlyMemory2D<float> values) {
        float[] texels = [.. values.Span];
        return PixelTable.Validated([.. texels.Select(static value => new Vector4(value, 0f, 0f, 0f))], values.Width);
    }

    private static metal_table_texture Thresholds(ThresholdMap thresholds, Func<TextureBinding, metal_table_texture> bind)
        => thresholds switch {
            ThresholdMap.Rounding or ThresholdMap.WhiteNoise => default,
            ThresholdMap.Ordered ordered => bind(Texels(ordered.Thresholds)),
            ThresholdMap.BlueNoise => bind(ThresholdMap.BlueNoise.Texture),
        };

    // --- [FIELDS]

    private static Fin<Work> Interpreted(
        ProceduralField field, DistanceField region, Matrix3x2 frame, Func<metal_field_program_parameters, Parameters> record,
        long samples = 1L, Seq<PixelPass> inputs = default)
        => from program in DistancePrograms.Encode(region, frame, record)
           let dispatch = program.Record.Called(Named(field)) with { WorkUnits = samples * program.Instructions }
           select (Work)new Work.Kernel(dispatch, inputs);

    // --- [CODES]

    internal static string Named(object value) => s_names(value.GetType());

    internal static string Named(object value, object variant) => s_variants((value.GetType(), variant.GetType()));
}
