using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using static Rasm.Metal.Pictures.KernelRecord;
using static Rasm.Metal.Pipelines.PixelKernels;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProceduralKernels {
    private const float GhostRim = -0.2f;
    private const float GhostClipping = 0.35f;
    private static readonly PixelExtent s_rampBins = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelExtent s_rampBlocks = PixelExtent.Validated(8, 8).ThrowIfFail();

    // --- [FIELDS]

    internal static Fin<Work> Generated(Picture.Generated generated)
        => (generated.Field switch {
            ProceduralField.DepthVeil veil => new Work.Kernel(KernelRecord.Of(new Depth_veil { density = veil.Density }).Called(ShaderFunction.ImagingDepthVeil), [veil.Distances]),
            Reprojection projected => Reprojections.Encode(projected, generated.Extent),
            Finishing finishing => EffectKernels.Encode(finishing, generated.Extent),
            Drafting drawing => EffectKernels.Encode(drawing, generated.Extent),
            ProceduralField.AirTable table => Atmospheres.Encode(table),
            ProceduralField.ClearSky sky => Atmospheres.Encode(sky, generated.Extent),
            ProceduralField.CloudDeck clouds => Atmospheres.Encode(clouds, generated.Extent),
            ProceduralField.AirLayer air => Atmospheres.Encode(air, generated.Extent),
            ProceduralField.Slice slice => Atmospheres.Encode(slice, generated.Extent),
            Shading shade => EffectKernels.Encode(shade, generated.Extent),
            Matching match => ColorMatching.Encode(match, generated.Extent),
            Printing print => Impressions.Encode(print, generated.Extent),
            Tiling tiles => Tilings.Encode(tiles, generated.Extent),
            ProceduralField.Fog fog =>
                from noise in fog.Variation is 0f ? default(metal_noise_source_parameters) : fog.Source.Parameters(fog.Time)
                select (Work)Dispatch(bind => new Fog_layer {
                    density = fog.Density.Parameters(plane => bind(plane)), falloff = fog.Falloff, up = fog.Up, sun = fog.Sun, glow = fog.Glow, forward = fog.Forward,
                    view = new Camera(Matrix4x4.Identity, fog.Lens, None).Metric(), noise = noise, frame = fog.Frame, seed = fog.Seed.Parameters(),
                    start = fog.Extinction.Start, extinction = 1f / fog.Extinction.AttenuationLength,
                    cutoff = fog.Extinction.Cutoff.IfNone(float.PositiveInfinity), variation = fog.Variation,
                }, [ColorKernels.Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer), fog.Depth]),
            ProceduralField.Starfield { Settings: var sky, Stars: var stars } starfield =>
                from nebula in sky.UsesNebulaNoise ? sky.Nebula.Parameters(stars.Elements.Time) : default(metal_noise_source_parameters)
                from dust in (sky.Dust > 0f ? sky.DustNoise : default).Traverse(source => source.Parameters(stars.Elements.Time)).As()
                from visits in Populations.Visits(starfield)
                let shutter = (float)sky.Shutter.TotalSeconds
                select (Work)Dispatch(bind => new Starfield_layer {
                    stars = new metal_star_parameters {
                        population = stars.Parameters(plane => bind(plane)), instrument = starfield.Instrument.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                        instrument_radius = sky.Instrument.Map(held => (float)(held.Field / sky.View)).IfNone(0f), streak = sky.Velocity * shutter, flight = sky.Flight * shutter,
                        zenith = new Vector3(0f, -(float)sky.View.Radians, (float)sky.Zenith.Radians), extinction = sky.AirOpacity,
                        halo = sky.Halo, halo_radius = sky.HaloRadius, halo_falloff = sky.HaloFalloff, spikes = sky.Spikes, spike_length = sky.SpikeLength, spike_width = sky.SpikeWidth,
                        spike_count = sky.Points, spike_angle = (float)double.Ieee754Remainder(sky.SpikeRotation.Radians, double.Tau), twinkle = sky.Twinkle,
                        twinkle_rate = sky.TwinkleRate, twinkle_color = sky.TwinkleColor, shutter = shutter, floor = sky.Floor, crowding = sky.Crowding,
                    },
                    nebula = nebula, frame = starfield.Frame, within = starfield.Shares, star_color_count = (uint)starfield.StarColors.Samples.Length,
                    nebula_density = sky.NebulaDensity, nebula_gain = Gain(sky.NebulaExposure), dust = sky.Dust, dimming = 1f - float.Exp2(sky.SkyExposure),
                    dust_noise = dust.IfNone(nebula), nebula_mask = starfield.NebulaMask.Map(plane => bind(plane)).IfNone(default(metal_table_texture)),
                    dust_mask = starfield.DustMask.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), dust_band = sky.DustBand,
                    extinction = sky.Extinction, nebula_power = sky.NebulaPower, nebula_alignment = sky.NebulaAlignment, dust_alignment = sky.DustAlignment,
                }, [ColorKernels.Table([.. starfield.StarColors.Samples, .. starfield.NebulaColors.Samples], starfield.Encoding.Transfer)]),
            ProceduralField.InstrumentSpread { Instrument: var pupil } => new Work.Kernel(KernelRecord.Of(new star_instrument {
                wavelength = pupil.Bands * 1e-9f, bandwidth = pupil.Bandwidth, aperture = (float)pupil.Aperture.Meters, obstruction = pupil.Obstruction,
                edge_angle = (float)pupil.EdgeAngle.Radians, edges = (uint)pupil.Edges, vanes = (uint)pupil.Vanes, vane_width = (float)pupil.VaneWidth.Meters,
                vane_angle = (float)pupil.VaneAngle.Radians, field = (float)pupil.Field.Radians, samples = (uint)pupil.Samples,
            }).Called(ShaderFunction.StarInstrumentSpread)),
            ProceduralField.InstrumentReach reach => new Work.Kernel(new KernelRecord(ShaderFunction.StarInstrumentReach), [reach.Instrument]),
            ProceduralField.FilmTable film => Films.Table(film, generated.Extent),
            ProceduralField.FlickerStops lamp => Dispatch(new Flicker_stops {
                depth = lamp.Depth, position = lamp.Position, octaves = lamp.Flutter.Parameters(), seed = lamp.Seed.Parameters(),
            }, []),
            ProceduralField.ScatterSites sites => Work.Draw((sites, generated.Extent), generated.Extent, Populations.Relaxed),
            ProceduralField.PopulationLayer population =>
                from visits in Populations.Visits(population)
                let colors = ColorKernels.Table([.. population.Colors.Samples, Vector4.Zero], population.Encoding.Transfer)
                from work in population.Outline.Match(
                    Some: outline => Interpreted(outline, Matrix3x2.Identity, program => KernelRecord.Of(bind => Populations.Layer(population, plane => bind(plane), program)), [colors]),
                    None: () => Dispatch(bind => Populations.Layer(population, plane => bind(plane), default), [colors]))
                select work,
            ProceduralField.SkyProfile profile => Skies.Encode(profile, generated.Extent),
            ProceduralField.SkyKey sky => Skies.Encode(sky, generated.Extent),
            ProceduralField.LevelKey level => Fault.Unless(level.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, level.Softness)
                .Map(_ => level.Channel.Code() switch {
                    var measure and (Selection_measure.hue or Selection_measure.saturation or Selection_measure.coverage) => new Selection_key {
                        measure = measure, low = level.Levels.Low, high = level.Levels.High, softness = level.Softness * (measure is Selection_measure.hue ? 0.125f : 0.25f),
                    },
                    var light => new Selection_key {
                        measure = light, low = Stops(level.Levels.Low), high = Stops(level.Levels.High), softness = level.Softness * 0.75f,
                        axis = level.Channel == EdgeChannel.Luma ? level.Working.Luminance : Vector3.Zero,
                    },
                }).Map(key => Selected(level.Input, [KernelRecord.Of(new Selection_term { key = key, share = 1f })])),
            ProceduralField.GeometryKey geometry => Fault.Unless(float.IsFinite(geometry.Low) && float.IsFinite(geometry.High), ImagingReason.Range, (geometry.Low, geometry.High))
                .Map(_ => Selected(geometry.Guide, Ramp(geometry))),
            ProceduralField.Peaks peaks => new Work.Kernel(
                KernelRecord.Of(new Peak_key { light = new Light_weights { rgb = peaks.Working.Luminance }, stops = peaks.Stops, within = peaks.Within }).Called(ShaderFunction.ImagingPeakKey),
                [peaks.Input, peaks.Finest, peaks.Fine, peaks.Coarse, peaks.Coarsest, peaks.Brightest]),
            ProceduralField.DepthMeters depth => new Work.Kernel(KernelRecord.Of(new shading_camera_depth { scale = depth.Meters }).Called(ShaderFunction.DepthMeters), [depth.Distances]),
            ProceduralField.UnitNormals normals => new Work.Kernel(new KernelRecord(ShaderFunction.UnitNormals), [normals.Sums]),
            ProceduralField.ReferencePicture { Lighting: var lighting } =>
                from table in PixelTable.Row([.. lighting.Highlights.Bind(static lamp => Seq(
                    new Vector4(lamp.Center, lamp.Sharpness, lamp.Intensity), new Vector4(lamp.Gel.Color, 0f))), Vector4.Zero])
                select (Work)new Work.Kernel(KernelRecord.Of(lighting.Parameters()).Called(ShaderFunction.ImagingReferencePicture), [table]),
            ProceduralField.Flare flare =>
                from visible in Visible(flare, generated.Extent)
                let ramps = Seq<(Option<(RampTable Colors, float Stops)> Band, Func<Flare_spectra, Flare_ramp, Flare_spectra> Place)>(
                    (flare.Hotspot, static (held, ramp) => held with { hotspot = ramp }),
                    (flare.Starburst, static (held, ramp) => held with { starburst = ramp }),
                    (flare.Bar, static (held, ramp) => held with { bar = ramp }),
                    (flare.Ring, static (held, ramp) => held with { ring = ramp }),
                    (flare.Ghosts, static (held, ramp) => held with { ghosts = ramp }))
                    .Choose(static row => row.Band.Map(band => (band.Colors, row.Place))).Strict()
                let bar = double.SinCos(flare.BarAngle.Radians)
                select (Work)Dispatch(new Flare_layer {
                    anchor = Anchored(flare.Anchor), streaks = flare.Streaks.Parameters(),
                    lens = new Lens {
                        pupil = new Lens_pupil { iris = flare.Aperture.Parameters(), axial_color = flare.Fringe, spherical = GhostRim, barrel = GhostClipping },
                    },
                    field = flare.Field.Parameters(), draws = flare.Draws.Parameters(),
                    spectra = ramps.Fold((Start: 0U, Spectra: default(Flare_spectra)), static (held, row) => (
                        held.Start + (uint)row.Colors.Samples.Length,
                        row.Place(held.Spectra, new Flare_ramp { first = held.Start, count = (uint)row.Colors.Samples.Length, offset = row.Colors.Sampling.Offset }))).Spectra,
                    frame = flare.Frame, hotspot_gain = Gain(flare.Hotspot.Map(static band => band.Stops)), hotspot_size = flare.HotspotSize, hotspot_band = flare.HotspotBand,
                    starburst_gain = Gain(flare.Starburst.Map(static band => band.Stops)), starburst_length = flare.StarburstLength, starburst_density = flare.StarburstDensity,
                    starburst_sharpness = flare.StarburstSharpness, shimmer = flare.Shimmer, bar_gain = Gain(flare.Bar.Map(static band => band.Stops)), bar_length = flare.BarLength,
                    bar_thickness = flare.BarThickness, bar_turn = new Vector2((float)bar.Sin, (float)bar.Cos),
                    ring_gain = Gain(flare.Ring.Map(static band => band.Stops)), ring_radius = flare.RingRadius, ring_width = flare.RingWidth, ring_band = flare.RingBand,
                    ring_magnification = flare.RingMagnification, ghost_gain = Gain(flare.Ghosts.Map(static band => band.Stops)), ghost_size = flare.GhostSize, ghost_first = flare.GhostFirst,
                    ghost_last = flare.GhostLast, ghost_variation = flare.GhostVariation,
                    ghost_softness = flare.GhostSoftness, ghost_count = flare.GhostCount,
                    bar_falloff = flare.BarFalloff, ghost_spacing = flare.GhostSpacing,
                },
                [
                    ramps.IsEmpty ? Clear : ColorKernels.Table([.. ramps.Bind(static row => toSeq(row.Colors.Samples))], flare.Encoding.Transfer),
                    visible,
                ]),
            ProceduralField.Rays rays => Marched(rays, generated.Extent),
            ProceduralField.Normals normals => new Work.Kernel(NormalDispatch(normals)),
            ProceduralField.Tiled tiled => new Work.Kernel(KernelRecord.Of(bind => new metal_tiled_parameters {
                tile = bind(tiled.Tile), frame = tiled.Frame, has_seed = tiled.Seed.IsSome.Flag,
                seed = tiled.Seed.Map(static seed => seed.Parameters()).IfNone(new metal_seed_parameters()),
            })),
            ProceduralField.NoiseMask mask => Work.Draw((mask, generated.Extent), generated.Extent, NoiseMasks.Ranked),
            ProceduralField.Patches patches => Dispatch(KernelRecord.Of(new field_patches {
                reach = patches.Reach, finest = patches.Finest, exponent = patches.Exponent, share = patches.Share, rise = patches.Rise, stretch = patches.Stretch,
                seed = XxHash32.HashToUInt32(MemoryMarshal.AsBytes<HashSeed>([patches.Seed])),
            }).Called(ShaderFunction.ImagingPatches), []),
            ProceduralField.Distance distance => Interpreted(distance.Field, distance.Frame, static header => KernelRecord.Of(header).Called(ShaderFunction.Distance)),
            ProceduralField.ScatterCoverage scattered => new Work.Kernel(KernelRecord.Of(bind => new metal_scatter_coverage_parameters {
                scatter = Scattering(scattered.Elements, plane => bind(plane)), softness = scattered.Softness,
            })),
            ProceduralField.Focus focus => Interpreted(focus.Region, focus.Frame, header =>
                KernelRecord.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap })),
            ProceduralField.Spread spread => (spread.Function, new Spread_block { width = generated.Extent.Width, height = generated.Extent.Height }) switch {
                (PointSpread.Veiling veiling, var block) => Dispatch(new Eye_spread { block = block, degrees_per_pixel = (float)veiling.DegreesPerPixel }, []),
                (PointSpread.Diffraction diffraction, var block) => Dispatch(new Diffraction_spread {
                    block = block, iris = diffraction.Pupil.Parameters(), radius = (float)diffraction.Airy, dispersion = diffraction.SpectralSpread,
                    gamut = diffraction.Working.Parameters(),
                }, []),
                (PointSpread.Bokeh bokeh, var block) => Dispatch(new Defocus_spread {
                    block = block,
                    pupil = new Lens_pupil { iris = bokeh.Iris.Parameters(), axial_color = (float)bokeh.Fringe }, radii = bokeh.Radii,
                }, []),
            },
            ProceduralField.Surface surface => (surface.Glass, new Glass_texture { cell = surface.Scale, seed = surface.Seed.Parameters(), edge = 2f, dome = 1f, pressed = 1f }) switch {
                (GlassSurface.Raindrops rain, _) => surface.Drops.ToFin(Fault.Of(MetalReason.Missing, rain))
                .Map<Work>(placed => new Work.Kernel(KernelRecord.Of(bind => new Surface_raindrops_parameters {
                    elements = Scattering(placed, plane => bind(plane)), variation = rain.Variation, softness = rain.Softness, lens = rain.Lens,
                    trails = rain.Trails, direction = (float)rain.Direction.Radians, length = rain.Length,
                }))),
                (GlassSurface.Frosted frosted, var glass) => Dispatch(glass with { pressed = 0f, roughness = 1f, octaves = frosted.Octaves.Parameters() }, []),
                (GlassSurface.Blocks, var glass) => Dispatch(glass with { edge = 4f, corners = 1f, mean = 0.64f }, []),
                (GlassSurface.Canvas, var glass) => Dispatch(glass with { cell = 0.5f * glass.cell, corners = 1f, woven = 1f, mean = 0.5f }, []),
                (GlassSurface.TinyLens, var glass) => Dispatch(glass with { dome = 0.5f, mean = float.Pi / 6f }, []),
            },
            ProceduralField.Noise noise => noise.Source.Parameters(noise.Time, noise.FourthCoordinate).Map<Work>(source => new Work.Kernel(
                KernelRecord.Of(new metal_noise_parameters {
                    source = source, frame = noise.Frame, seed = noise.Seed.Parameters(), fourth_coordinate = noise.FourthCoordinate,
                }))),
            ProceduralField.STMap => Fault.Of(ImagingReason.Unsupported, nameof(ProceduralField.STMap)),
            ProceduralField.DensityLayer layer =>
                from noise in layer.Source.Parameters(layer.Time)
                from bend in layer.Warp is 0f ? default(metal_noise_source_parameters) : (layer.Source with { Basis = layer.WarpBasis }).Parameters(layer.Time)
                let vortex = layer.Vortex.IfNone(static () => VortexField.Default with { Radius = ShortSideLength.Create(0f) })
                select (Work)new Work.Kernel(KernelRecord.Of(bind => new imaging_density_picture {
                    paint = new imaging_density_transfer {
                        colors = bind(ColorKernels.Table(layer.Colors.Samples.AsSpan(), layer.Encoding.Transfer)),
                        glow = layer.Glow.Map(ramp => bind(ColorKernels.Table(ramp.Samples.AsSpan(), layer.Encoding.Transfer))).IfNone(default(metal_table_texture)),
                        extinction = new Vector3(layer.Extinction.IfNone(-1f)), absorbed = 1f, toward = new Vector3(layer.Lighting, 0f), shadow = layer.Shadow,
                        lit = layer.Lit, risen = layer.Risen, level = layer.Level,
                    },
                    cover = new metal_varying_parameters { value = 1f, least = 1f },
                    matter = new imaging_noise_density {
                        noise = noise, bend = bend, seed = layer.Seed.Parameters(), bend_reach = layer.Warp,
                        vortex_radius = vortex.Radius, vortex_twist = (float)vortex.Twist.Revolutions, vortex_tunnel = vortex.Tunnel, vortex_turns = vortex.Turns(layer.Time),
                        vortex_arms = (uint)vortex.Arms,
                        envelope = layer.Envelope.Map(static envelope => new Vector3(Vector2.One / new Vector2(envelope.Width, envelope.Height), 0f)).IfNone(Vector3.Zero),
                        contrast = layer.Contrast, bank = layer.Bank,
                    },
                    frame = layer.Frame,
                }).Called(ShaderFunction.ImagingDensity)),
            ProceduralField.Flame { Shape: var shape } flame => Dispatch(
                bind => new Flame {
                    glow = bind(ColorKernels.Table(flame.Glow.Samples.AsSpan(), flame.Encoding.Transfer)), frame = flame.Frame, seed = flame.Seed.Parameters(),
                    width = shape.Width, height = shape.Height, root = (float)shape.Root, lean = flame.Lean, climb = flame.Climb, churn = flame.Churn,
                    fold = shape.Fold, stretch = shape.Stretch, octaves = shape.Folds.Parameters(), turbulence = shape.Turbulence, sway = shape.Sway,
                    sheet = (float)shape.Sheet, soot = shape.Soot, cooling = (float)shape.Cooling, slices = (uint)shape.Slices,
                },
                []),
            ProceduralField.Embers { Style: var style } embers => Dispatch(
                bind => new Embers {
                    glow = bind(ColorKernels.Table(embers.Glow.Samples.AsSpan(), embers.Encoding.Transfer)), sparks = Scattering(embers.Sparks, plane => bind(plane)), frame = embers.Frame, within = embers.Shares,
                    width = embers.Plume.Map(static shape => (float)shape.Width).IfNone(0f), height = embers.Plume.Map(static shape => (float)shape.Height).IfNone(1f),
                    lean = embers.Lean, streak = style.Streak, halo = (float)style.Halo, halo_reach = style.HaloReach, reflected = (float)style.Reflected,
                },
                []),
            ProceduralField.Particles particles => Particles.Encode(particles, generated.Extent),
            ProceduralField.RampGradient gradient => Dispatch(
                new Ramp_gradient {
                    frame = gradient.Frame, extent = gradient.Extent, kind = gradient.Kind.Map(linear: Gradient_kind_code.linear, radial: Gradient_kind_code.radial,
                        angular: Gradient_kind_code.angular, box: Gradient_kind_code.box),
                },
                Summed(gradient.Colors, gradient.Encoding, WaveProfile.Saw)),
            ProceduralField.Stripes stripes => Striped(stripes),
            ProceduralField.CornerColors corners => new Work.Kernel(
                KernelRecord.Of(corners.Ease).Called(ShaderFunction.CornerColors), [ColorKernels.Table(corners.Encoding, corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft)]),
            ProceduralField.ColorFieldLayer field => Dispatch(new Color_field_layer {
                falloff = field.Falloff, grain = field.Grain,
                hue = field.Hue, seed = field.Seed.Parameters(),
            }, [field.Points]),
            ProceduralField.Grid { Settings: var grid } layer => Dispatch(new Grid_layer {
                frame = layer.Frame, seed = layer.Seed.Parameters(), band = layer.Band,
                pattern = grid.Pattern.Map(lines: Grid_pattern_code.lines, checker: Grid_pattern_code.checker, brick: Grid_pattern_code.brick,
                    dots: Grid_pattern_code.dots, hexagon: Grid_pattern_code.hexagon, triangle: Grid_pattern_code.triangle),
                row_height = grid.Cell, brick_width = grid.Cell * (float)grid.Aspect, offset = grid.Offset, offset_frequency = grid.OffsetPeriod,
                squash = (float)grid.Squash, squash_frequency = grid.SquashPeriod, mortar_size = grid.LineWidth.Share, color_spread = (float)grid.ColorSpread,
            }, [ColorKernels.Table(layer.Encoding, grid.LineColor, grid.CellColor, grid.AlternateColor)]),
            ProceduralField.ShapeLayer shape => Dispatch(shape.Style.Parameters(shape.Frame, shape.Seed, shape.Band),
                [shape.Distances, ColorKernels.Table(shape.Encoding, shape.Style.Outline.Cons(shape.Style.Fill.ToSeq()))]),
            ProceduralField.ShapeCopies copies => Interpreted(copies.Field, Matrix3x2.Identity,
                    program => KernelRecord.Of(bind => new Shape_copies {
                        program = program, elements = Scattering(copies.Elements, plane => bind(plane)),
                        radius = copies.Radius, turn = copies.Turn, size_spread = copies.SizeSpread, thinness = copies.Thinness,
                        style = copies.Style.Parameters(Matrix3x2.Identity, copies.Seed, copies.Band),
                    }), [ColorKernels.Table(copies.Encoding, copies.Style.Outline.Cons(copies.Style.Fill.ToSeq()))]),
            ProceduralField.Bolt bolt =>
                from paths in PixelExtent.Validated((1 << ProceduralField.Bolt.Levels) + 1, int.CreateSaturating(1L + bolt.Branches))
                select (Work)Dispatch(new Bolt_field {
                    frame = bolt.Frame, gain = Gain(bolt.Glow),
                    reach = bolt.GlowReach,
                }, [PixelKernel.Of(bolt.Parameters()).Drawn(paths)]),
            ProceduralField.DamagedSignal signal => new Work.Kernel(
                KernelRecord.Of(bind => signal.Parameters(Scattering(signal.Blocks, plane => bind(plane)))).Called(ShaderFunction.ImagingGlitch), [signal.Codes, .. signal.Motion.Map(static motion => motion.Vectors).ToSeq()]),
            ProceduralField.VideoReception video => Received(video),
            ProceduralField.DisplayResponse cells => Dispatch(KernelRecord.Of(cells.Response).Called(ShaderFunction.ImagingDisplayRespond), [cells.Picture, .. cells.Prior.ToSeq()]),
            ProceduralField.DisplayWear worn => Dispatch(KernelRecord.Of(worn.Screen).Called(ShaderFunction.ImagingDisplayWear) with { Buffers = [Rows(worn.Wear)] }, [worn.Picture, .. worn.Prior.ToSeq()]),
            ProceduralField.DisplayFace display => Displayed(display, generated.Extent),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    private static Fin<Work> Displayed(ProceduralField.DisplayFace display, PixelExtent extent) {
        Display_screen screen = display.Machine.Screen;
        Display_wall wall = screen.wall;
        (int columns, int rows) = wall.repeated is 0u ? (int.Max(1, (int)wall.columns), int.Max(1, (int)wall.rows)) : (1, 1);
        return from size in (screen.face with { size = new Vector2(screen.face.size.X * columns, screen.face.size.Y * rows) }).Halo()
               let reduced = (Picture)new Picture.Generated(size, new ProceduralField.DisplayResponse(display.Picture))
               let halo = Seq(0u, 1u).Fold(reduced, (held, axis) => (Kernel(screen, ShaderFunction.ImagingDisplayHalo) with { Constants = [((int)MediaTypes.display_constant_halo_axis, axis)] }).Drawn(size, held))
               from shown in display.Machine switch {
                   DisplayMachine.Tube { Set: var tube } =>
                       from beams in PixelExtent.Validated(extent.Width, int.CreateSaturating(2L * tube.lines * rows))
                       from loads in PixelExtent.Validated(columns, size.Height)
                       let line = (size.Height + rows - 1) / rows
                       let load = new KernelRun(Kernel(tube, ShaderFunction.ImagingTubeSupply) with { Reads = [reduced] }, new KernelOutput.Picture(loads)) {
                           Grid = KernelGrid.Groups(columns, (size.Height + line - 1) / line),
                       }.Picture()
                       select Viewed(tube, ShaderFunction.ImagingTubeFace, [halo, load], picture => Kernel(tube, ShaderFunction.ImagingTubeBeam).Drawn(beams, picture, load)),
                   DisplayMachine.Panel { Set: var panel } =>
                       from lit in Picture.Table([Vector4.One])
                       from zones in panel.backlight is { columns: > 0u, rows: > 0u } light
                           ? PixelExtent.Validated((int)light.columns, (int)light.rows).Map(cells => Kernel(ShaderFunction.ImagingPanelZones).Drawn(cells, reduced))
                           : Fin.Succ(lit)
                       select Viewed(panel, ShaderFunction.ImagingPanelFace, [halo, zones], identity, Some(lit)),
               }
               select shown;

        Work Viewed<T>(T machine, ShaderFunction function, Seq<Picture> beside, Func<Picture, Picture> plane, Option<Picture> wallPaint = default) where T : unmanaged {
            Picture light = plane(display.Picture);
            return new Work.Kernel(KernelRecord.Of(machine).Called(function) with { Buffers = [Rows(display.View)] },
                [light, .. beside, display.Prior.Map(plane).IfNone(light), display.Dose.IfNone(Clear), .. wallPaint.Map(paint => display.Wall.IfNone(paint)).ToSeq(), .. display.Tile.ToSeq()]);
        }
    }

    private sealed record SignalStage(ShaderFunction Function, Video_wiring Wiring, Option<KernelRows> Rows = default, Option<Video_drive> Drive = default);

    private static Fin<Work> Received(ProceduralField.VideoReception video) {
        Video_path path = video.Path;
        Seq<Video_link> links = toSeq(((ReadOnlySpan<Video_link>)path.links).ToArray()).Bind(static link => toSeq(Enumerable.Repeat(link, (int)link.copies))).Strict();
        uint frame = unchecked((uint)(long)double.Floor(double.Max(path.seconds, 0d) / ((double)path.standard.raster.line * path.standard.raster.lines)));
        (Seq<SignalStage> route, Video_wiring wiring) = links.Fold((Stages: Seq<SignalStage>(), Wiring: Video_wiring.component), (held, link) => (
            held.Stages + Rewired(path.receiver.decoder, held.Wiring, link.channel.wiring) + Crossing(link) + (link.tape.deviation > 0f ? Copying(link) : []),
            link.tape.deviation > 0f ? Video_wiring.component : link.channel.wiring));
        Video_wiring last = links.Last.Map(static link => link.channel.wiring).IfNone(Video_wiring.component);
        Seq<SignalStage> stages = (route + Rewired(path.receiver.decoder, wiring, last) + Rewired(path.receiver.decoder, last, Video_wiring.component)).Strict();
        return from signal in path.Signal
               from pulses in PixelExtent.Validated(2, signal.Height)
               from timing in PixelExtent.Validated(3, signal.Height)
               let source = Scanned(path.camera, [video.Picture, .. video.Following.ToSeq()], signal)
               let received = stages.Map(static (stage, index) => (Stage: stage, Place: (uint)index + 1u)).Fold(source, (held, row) => new KernelRun(
                   Kernel(Sent(row.Stage.Wiring, row.Place), row.Stage.Function) with {
                       Reads = [held, .. row.Stage.Drive.Map(drive => KernelResource.Of(Driving(drive, signal))).ToSeq(), .. row.Stage.Rows.ToSeq()],
                   }, new KernelOutput.Picture(signal)) {
                   Grid = row.Stage.Function is ShaderFunction.ImagingVideoPhase ? Some(KernelGrid.Groups(1, signal.Height)) : None,
               }.Picture())
               let measured = new KernelRun(Kernel(Sent(last, 0u), ShaderFunction.ImagingVideoMeasure) with { Reads = [received] }, new KernelOutput.Picture(pulses)) {
                   Grid = KernelGrid.Groups(1, signal.Height),
               }.Picture()
               let locked = new KernelRun(Kernel(Sent(last, 0u), ShaderFunction.ImagingVideoLock) with { Reads = [measured, KernelResource.Unbound, KernelRows.Of(path.receiver)] }, new KernelOutput.Picture(timing)) {
                   Grid = KernelGrid.Threads(1),
               }.Picture()
               select (Work)Dispatch(KernelRecord.Of(Sent(last, 0u)).Called(ShaderFunction.ImagingVideoSweep) with { Buffers = [Rows(path.receiver)] }, [received, locked]);

        Video_signal Sent(Video_wiring wires, uint place) => new() { standard = path.standard, wiring = wires, frame = frame, place = place, seed = path.seed };

        Picture Scanned(Video_camera camera, Seq<Picture> pictures, PixelExtent signal)
            => Kernel(Sent(Video_wiring.component, 0u), ShaderFunction.ImagingVideoScan).Drawn(signal, [
                pictures[0], KernelResource.Of(pictures.At(1)), KernelResource.Of(pictures.At(2)), KernelRows.Of(camera),
            ]);

        Option<Picture> Driving(Video_drive drive, PixelExtent signal)
            => (drive switch {
                Video_drive.none => None,
                Video_drive.shown => video.Shown,
                Video_drive.first or Video_drive.second or Video_drive.third or Video_drive.fourth => video.Drives.At((int)(drive - Video_drive.first)),
            }).Map(picture => Scanned(default, [picture], signal));

        Seq<SignalStage> Rewired(Video_decoder decoder, Video_wiring before, Video_wiring after)
            => (before == after, before, after) switch {
                (true, _, _) => [],
                (_, Video_wiring.component, _) => Encoded(after),
                (_, _, Video_wiring.component) => Decoded(decoder, before),
                _ => Decoded(decoder, before) + Encoded(after),
            };

        Seq<SignalStage> Encoded(Video_wiring wires)
            => path.standard.carrier.system is Video_color_system.secam
                ? [new(ShaderFunction.ImagingVideoPhase, wires), new(ShaderFunction.ImagingVideoEncode, wires)]
                : [new(ShaderFunction.ImagingVideoEncode, wires)];

        static Seq<SignalStage> Decoded(Video_decoder decoder, Video_wiring wires)
            => [new(ShaderFunction.ImagingVideoDemodulate, wires, KernelRows.Of(decoder)), new(ShaderFunction.ImagingVideoDecode, wires, KernelRows.Of(decoder))];

        static Seq<SignalStage> Crossing(Video_link link)
            => (Bends(link.patch) ? Seq(new SignalStage(ShaderFunction.ImagingVideoPatch, link.channel.wiring, KernelRows.Of(link.patch), link.drive)) : [])
                + (Disturbs(link.channel) ? Seq(new SignalStage(ShaderFunction.ImagingVideoTransmit, link.channel.wiring, KernelRows.Of(link.channel))) : []);

        Seq<SignalStage> Copying(Video_link link)
            => Rewired(link.tape.input, link.channel.wiring, Video_wiring.component)
                + Seq(new SignalStage(ShaderFunction.ImagingTapeRecord, Video_wiring.component, KernelRows.Of(link.tape), link.drive), new SignalStage(ShaderFunction.ImagingTapePlay, Video_wiring.component, KernelRows.Of(link.tape), link.drive));

        static bool Bends(Video_patch patch)
            => (patch.gain, patch.bias, patch.fold, patch.smear, patch.oscillator, patch.mix, patch.product, patch.key_width, patch.pull) is not (0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f);

        static bool Disturbs(Video_channel channel)
            => (channel.loss, channel.carrier_noise, channel.noise, channel.bandwidth, channel.echo, channel.beat, channel.hum) is not (0f, 0f, 0f, 0f, 0f, 0f, 0f);
    }

    private static Work Selected(Picture input, Seq<KernelRecord> terms)
        => new Work.Kernel(KernelRecord.Of(new Selection { terms = (uint)terms.Count }).Followed(terms).Called(ShaderFunction.ImagingSelection), [input]);

    private static Seq<KernelRecord> Ramp(ProceduralField.GeometryKey key) {
        float middle = (key.Low + key.High) * 0.5f;
        Selection_key rising = new() {
            measure = (key.Axis.IsSome, key.Depth.IsSome) switch {
                (false, _) => Selection_measure.value,
                (true, true) => Selection_measure.height,
                (true, false) => Selection_measure.facing,
            },
            low = key.Low <= key.High ? middle : float.NegativeInfinity, high = key.Low <= key.High ? float.PositiveInfinity : middle,
            softness = float.Abs(key.High - key.Low) * 0.5f, axis = key.Axis.IfNone(Vector3.Zero),
        };
        return KernelRecord.Of(new Selection_term { key = rising, share = 1f }).Cons(key.Depth.Filter(_ => key.Axis.IsSome).ToSeq().Map(static depth => KernelRecord.Of(bind => new Selection_term {
            key = new Selection_key { picture = bind(depth), measure = Selection_measure.distance, low = float.NegativeInfinity, high = float.PositiveInfinity },
            join = Selection_join.intersect, share = 1f,
        })));
    }

    private static float Stops(float light) => float.IsFinite(light) ? float.Log2(float.Max(light, 1e-6f)) : light;

    internal static KernelRecord NormalDispatch(ProceduralField.Normals normals)
        => KernelRecord.Of(new metal_normals_parameters {
            seed = normals.Seed.Parameters(),
            has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0),
        });

    private static Work.Kernel Marched(ProceduralField.Rays rays, PixelExtent extent) {
        Anchor_parameters anchor = Anchored(rays.Anchor);
        Picture light = rays.Occluders.Map<Picture>(depth =>
            PixelKernel.Of(new Ray_occlusion { anchor = anchor }).Drawn(extent, [rays.Light, depth])).IfNone(rays.Light);
        return Dispatch(new Ray_march {
            anchor = anchor, seed = rays.Seed.Parameters(), reach = rays.Reach, jitter = rays.Jitter,
            gain = rays.Strength, falloff = rays.Falloff, samples = (uint)rays.Samples, density = 1f,
        }, [light, ColorKernels.Table(rays.Encoding, rays.Tint)]);
    }

    private static Work.Kernel Striped(ProceduralField.Stripes stripes) {
        (double sine, double cosine) = double.SinCos(stripes.Bend.Radians);
        return Dispatch(
            new Stripe_layer {
                frame = stripes.Frame, bend = new Vector2((float)cosine, (float)sine), wavelength = stripes.Wavelength, start = stripes.Start, radial = stripes.Radial,
            },
            Summed(stripes.Colors, stripes.Encoding, stripes.Profile, stripes.Duty));
    }

    private static Fin<Picture> Visible(ProceduralField.Flare flare, PixelExtent extent)
        => flare.Occluders.Traverse(depth => {
            float radius = (float)flare.OcclusionRadius.Match(Some: length => length.Pixels(extent), None: () => (double)flare.HotspotSize * extent.ShortSide);
            int side = int.CreateSaturating(double.Ceiling(2d * radius) + 1d);
            return PixelExtent.Validated(side, side).Map(size => Resampling.Summed(PixelKernel.Of(new Flare_occlusion { anchor = Anchored(flare.Anchor), radius = radius }).Drawn(size, [depth]), size));
        }).As().Map(visibility => visibility.IfNone(Clear));

    private static Anchor_parameters Anchored(LightAnchor anchor)
        => anchor switch {
            LightAnchor.Screen screen => new Anchor_parameters { position = screen.Position },
            LightAnchor.Projected projected => new Anchor_parameters { camera = projected.Camera.Parameters(), target = projected.Target, projected = 1u },
        };

    private static float Gain(Option<float> exposure) => exposure.Map(static held => float.Exp2(held)).IfNone(0f);

    private static Seq<KernelSource> Summed(RampTable ramp, ColorEncoding encoding, WaveProfile profile, float duty = 0.5f) {
        Picture bins = PixelKernel.Of(new Ramp_bins { profile = profile.Code, offset = ramp.Sampling.Offset, duty = duty }).Drawn(s_rampBins, [ColorKernels.Table(ramp.Samples.AsSpan(), encoding.Transfer)]);
        Picture within = new Picture.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true));
        Picture totals = Kernel(ShaderFunction.RampTotals).Drawn(s_rampBlocks, bins, within);
        return [bins, within, totals, new Picture.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false))];
    }

    private static Fin<Work> Interpreted(DistanceField region, Matrix3x2 frame, Func<metal_field_program_parameters, KernelRecord> record, params Seq<KernelSource> reads)
        => DistanceProgram.Encode(region, frame, record).Map(Work (program) => new Work.Kernel(program, reads));
}
