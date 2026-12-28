using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Passes;
using static Rasm.Metal.Pipelines.KernelPrograms;
using static Rasm.Metal.Pipelines.PixelKernels;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProceduralKernels {
    private const float GhostRim = -0.2f;
    private const float GhostClipping = 0.35f;
    private static readonly PixelExtent s_rampBins = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelExtent s_rampBlocks = PixelExtent.Validated(8, 8).ThrowIfFail();
    private static readonly SortOrder s_byInk = SortOrder.Keyed.Validated(0, @descending: false).ThrowIfFail();

    // --- [FIELDS]

    internal static Fin<Work> Generated(PixelPass.Generated generated)
        => (generated.Field switch {
            Enhancement filter => Enhancements.Encode(filter, generated.Extent),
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
            ProceduralField.Fog fog =>
                from noise in fog.Variation is 0f ? default(metal_noise_source_parameters) : fog.Source.Parameters(fog.Time)
                select (Work)Dispatch(bind => new Fog_layer {
                    density = fog.Density.Parameters(bind), falloff = fog.Falloff, up = fog.Up, sun = fog.Sun, glow = fog.Glow, forward = fog.Forward,
                    view = new Camera(Matrix4x4.Identity, fog.Lens, None).Metric(), noise = noise, frame = fog.Frame, seed = fog.Seed.Parameters(),
                    start = fog.Extinction.Start, extinction = 1f / fog.Extinction.AttenuationLength,
                    cutoff = fog.Extinction.Cutoff.IfNone(float.PositiveInfinity), variation = fog.Variation,
                }, [ColorKernels.Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer), fog.Depth], taps: 1L + noise.Units),
            ProceduralField.Starfield { Settings: var sky, Stars: var stars } starfield =>
                from nebula in sky.UsesNebulaNoise ? sky.Nebula.Parameters(stars.Elements.Time) : default(metal_noise_source_parameters)
                from dust in (sky.Dust > 0f ? sky.DustNoise : default).Traverse(source => source.Parameters(stars.Elements.Time)).As()
                from visits in Populations.Visits(starfield)
                let shutter = (float)sky.Shutter.TotalSeconds
                select (Work)Dispatch(bind => new Starfield_layer {
                    stars = new metal_star_parameters {
                        population = stars.Parameters(bind), instrument = starfield.Instrument.Map(bind).IfNone(default(metal_table_texture)),
                        instrument_radius = sky.Instrument.Map(held => (float)(held.Field / sky.View)).IfNone(0f), streak = sky.Velocity * shutter, flight = sky.Flight * shutter,
                        zenith = new Vector3(0f, -(float)sky.View.Radians, (float)sky.Zenith.Radians), extinction = sky.AirOpacity,
                        halo = sky.Halo, halo_radius = sky.HaloRadius, halo_falloff = sky.HaloFalloff, spikes = sky.Spikes, spike_length = sky.SpikeLength, spike_width = sky.SpikeWidth,
                        spike_count = sky.Points, spike_angle = (float)double.Ieee754Remainder(sky.SpikeRotation.Radians, double.Tau), twinkle = sky.Twinkle,
                        twinkle_rate = sky.TwinkleRate, twinkle_color = sky.TwinkleColor, shutter = shutter, floor = sky.Floor, crowding = sky.Crowding,
                    },
                    nebula = nebula, frame = starfield.Frame, within = starfield.Shares, star_color_count = (uint)starfield.StarColors.Samples.Length,
                    nebula_density = sky.NebulaDensity, nebula_gain = Gain(sky.NebulaExposure), dust = sky.Dust, dimming = 1f - float.Exp2(sky.SkyExposure),
                    dust_noise = dust.IfNone(nebula), nebula_mask = starfield.NebulaMask.Map(bind).IfNone(default(metal_table_texture)),
                    dust_mask = starfield.DustMask.Map(bind).IfNone(default(metal_table_texture)), dust_band = sky.DustBand,
                    extinction = sky.Extinction, nebula_power = sky.NebulaPower, nebula_alignment = sky.NebulaAlignment, dust_alignment = sky.DustAlignment,
                }, [ColorKernels.Table([.. starfield.StarColors.Samples, .. starfield.NebulaColors.Samples], starfield.Encoding.Transfer)],
                    taps: visits + nebula.Units + dust.Map(static held => held.Units).IfNone(0L)),
            ProceduralField.InstrumentSpread { Instrument: var pupil } => new Work.Kernel(Parameters.Of(new star_instrument {
                wavelength = pupil.Bands * 1e-9f, bandwidth = pupil.Bandwidth, aperture = (float)pupil.Aperture.Meters, obstruction = pupil.Obstruction,
                edge_angle = (float)pupil.EdgeAngle.Radians, edges = (uint)pupil.Edges, vanes = (uint)pupil.Vanes, vane_width = (float)pupil.VaneWidth.Meters,
                vane_angle = (float)pupil.VaneAngle.Radians, field = (float)pupil.Field.Radians, samples = (uint)pupil.Samples,
            }).Called("star_instrument_spread", (long)pupil.Samples * pupil.Samples * (4L + pupil.Vanes + pupil.Edges))),
            ProceduralField.InstrumentReach reach => new Work.Kernel(Parameters.NoArguments.Called("star_instrument_reach", generated.Extent.Width), [reach.Instrument]),
            ProceduralField.FilmTable film => Films.Table(film),
            ProceduralField.FlickerStops lamp => Dispatch(new Flicker_stops {
                depth = lamp.Depth, position = lamp.Position, octaves = lamp.Flutter.Parameters(), seed = lamp.Seed.Parameters(),
            }, [], taps: 2L * lamp.Flutter.Parameters().Folds),
            ProceduralField.ScatterSites sites => Work.Draw((sites, generated.Extent), new TensorImage(generated.Extent), Populations.Relaxed),
            ProceduralField.PopulationLayer population =>
                from visits in Populations.Visits(population)
                let colors = ColorKernels.Table([.. population.Colors.Samples, Vector4.Zero], population.Encoding.Transfer)
                from work in population.Outline.Match(
                    Some: outline => Interpreted(population, outline, Matrix3x2.Identity, program => Parameters.Of(bind => Populations.Layer(population, plane => bind(plane), program)), visits, [colors]),
                    None: () => Dispatch(bind => Populations.Layer(population, bind, default), [colors], taps: visits))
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
                        axis = level.Channel is EdgeSource.Luma luma ? luma.Working.Luminance : Vector3.Zero,
                    },
                }).Map(key => Selected(level.Input, [Parameters.Of(new Selection_term { key = key, share = 1f })])),
            ProceduralField.GeometryKey geometry => Fault.Unless(float.IsFinite(geometry.Low) && float.IsFinite(geometry.High), ImagingReason.Range, (geometry.Low, geometry.High))
                .Map(_ => Selected(geometry.Guide, Ramp(geometry))),
            ProceduralField.Peaks peaks => new Work.Kernel(
                Parameters.Of(new Peak_key { luminance = peaks.Working.Luminance, stops = peaks.Stops, within = peaks.Within }).Called("imaging_peak_key"),
                [peaks.Input, peaks.Finest, peaks.Fine, peaks.Coarse, peaks.Coarsest, peaks.Brightest]),
            ProceduralField.CellMeans means => Work.Draw((Means: means, generated.Extent), new TensorImage(generated.Extent),
                static (scope, state, destination) => (
                    from source in scope.Image(state.Means.Input)
                    from size in IO.lift(source.Dimensions)
                    from strip in IO.lift(PixelExtent.Validated(state.Extent.Width, size.Height))
                    from rows in scope.Scratch(strip)
                    from across in scope.Dispatch(Named(state.Means), rows, [source], Resampling.FootprintReads(size, strip))
                    from averaged in scope.Dispatch(Named(state.Means), destination, [rows], Resampling.FootprintReads(strip, state.Extent))
                    select averaged).Bracket()),
            ProceduralField.MosaicCells mosaic =>
                from means in ProceduralField.CellMeans.Fit(mosaic.Input, generated.Extent, mosaic.Cell, mosaic.Cell)
                select (Work)new Work.Kernel(
                    Parameters.Of(mosaic.Finish()).Called(mosaic),
                    [mosaic.Input, means, ColorKernels.Table(mosaic.Encoding, mosaic.GroutColor)]),
            ProceduralField.MosaicSites mosaic => Sites(mosaic, generated.Extent),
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
                        luminance = tiles.Encoding.Gamut.Luminance,
                        coloring = tiles.Coloring.Map(input: Glyph_coloring_code.input, text: Glyph_coloring_code.text, perCell: Glyph_coloring_code.per_cell),
                        saturation = tiles.Saturation, jitter = tiles.Jitter, side = (uint)tiles.Atlas.Side,
                        seed = tiles.Seed.Parameters(), alignment = tiles.FollowEdges > 0f ? bind(alignment) : default,
                    },
                    [
                        tiles.Input, atlas, means, new PixelPass.Sorted(new PixelPass.Kernel(Unary("glyph_inks"), [atlasMeans], ranks), s_byInk),
                        ColorKernels.Table(tiles.Encoding, tiles.Text, tiles.Background),
                    ]),
            ProceduralField.DepthMeters depth => new Work.Kernel(Parameters.Of(new metal_depth_coding { scale = depth.Meters }).Called("depth_meters"), [depth.Distances]),
            ProceduralField.UnitNormals normals => new Work.Kernel(Parameters.NoArguments.Called(normals), [normals.Sums]),
            ProceduralField.ReferenceScene scene =>
                from table in PixelTable.Row([.. scene.Highlights.Bind(static highlight => Seq(new Vector4(highlight.Center,
                    highlight.Sharpness, highlight.Intensity), new Vector4(highlight.Color, 0f))), Vector4.Zero])
                select (Work)Dispatch(scene.Lighting.Parameters(), [], taps: table.Width, tables: [table]),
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
                ], taps: flare.Ghosts.IsSome ? 1L + int.Max(flare.GhostCount, 0) : 1L),
            ProceduralField.Rays rays => Marched(rays, generated.Extent),
            ProceduralField.Normals normals => new Work.Kernel(NormalDispatch(normals)),
            ProceduralField.Tiled tiled => new Work.Kernel(Parameters.Of(bind => new metal_tiled_parameters {
                tile = bind(tiled.Tile), frame = tiled.Frame, has_seed = tiled.Seed.IsSome.Flag,
                seed = tiled.Seed.Map(static seed => seed.Parameters()).IfNone(new metal_seed_parameters()),
            }).Called(tiled)),
            ProceduralField.NoiseMask mask => Work.Draw((mask, generated.Extent), new TensorImage(generated.Extent), NoiseMasks.Ranked),
            ProceduralField.Spectral spectral => Work.Draw((spectral, generated.Extent), new TensorImage(generated.Extent), Fourier.Speckled),
            ProceduralField.Distance distance => Interpreted(distance, distance.Field, distance.Frame, static header => Parameters.Of(header)),
            ProceduralField.ScatterCoverage scattered => new Work.Kernel(Parameters.Of(bind => new metal_scatter_coverage_parameters {
                scatter = Scattering(scattered.Elements, plane => bind(plane)), softness = scattered.Softness,
            }).Called(scattered, taps: scattered.Elements.Cells)),
            ProceduralField.Focus focus => Interpreted(focus, focus.Region, focus.Frame, header =>
                Parameters.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap })),
            ProceduralField.Spread spread => spread.Function switch {
                PointSpread.Veiling veiling => Work.Draw((veiling, generated.Extent), Fourier.Layout(generated.Extent), Fourier.Veiled),
                PointSpread.Diffraction diffraction => Work.Draw((diffraction, generated.Extent), Fourier.Layout(generated.Extent), Fourier.Diffracted),
                PointSpread.Bokeh bokeh => Dispatch(new Defocus_spread {
                    block = new Spread_block { width = generated.Extent.Width, height = generated.Extent.Height },
                    pupil = new Lens_pupil { iris = bokeh.Iris.Parameters(), axial_color = (float)bokeh.Fringe }, radii = bokeh.Radii,
                }, [], taps: 4L * (1L + bokeh.Iris.Blades)),
            },
            ProceduralField.Surface surface => (surface.Glass, new Glass_texture { cell = surface.Scale, seed = surface.Seed.Parameters(), edge = 2f, dome = 1f, pressed = 1f }) switch {
                (GlassSurface.Raindrops rain, _) => surface.Drops.ToFin(Fault.Of(MetalReason.Missing, rain))
                .Map<Work>(placed => new Work.Kernel(Parameters.Of(bind => new Surface_raindrops_parameters {
                    elements = Scattering(placed, plane => bind(plane)), variation = rain.Variation, softness = rain.Softness, lens = rain.Lens,
                    trails = rain.Trails, direction = (float)rain.Direction.Radians, length = rain.Length,
                }).Called(surface, rain, placed.Cells))),
                (GlassSurface.Frosted frosted, var glass) => Dispatch(glass with { pressed = 0f, roughness = 1f, octaves = frosted.Octaves.Parameters() }, [],
                    taps: 4L * frosted.Octaves.Parameters().Folds),
                (GlassSurface.Blocks, var glass) => Dispatch(glass with { edge = 4f, corners = 1f, mean = 0.64f }, []),
                (GlassSurface.Canvas, var glass) => Dispatch(glass with { cell = 0.5f * glass.cell, corners = 1f, woven = 1f, mean = 0.5f }, []),
                (GlassSurface.TinyLens, var glass) => Dispatch(glass with { dome = 0.5f, mean = float.Pi / 6f }, []),
            },
            ProceduralField.Glyphs glyphs => Fault.Unless(generated.Extent == glyphs.Extent, MetalReason.Mismatch, (generated.Extent, glyphs.Extent))
                .Map(_ => Work.Draw(glyphs, new TensorImage(glyphs.Extent), CoreImageRendering.Glyphs)),
            ProceduralField.Noise noise => noise.Source.Parameters(noise.Time, noise.FourthCoordinate).Map<Work>(source => new Work.Kernel(
                Parameters.Of(new metal_noise_parameters {
                    source = source, frame = noise.Frame, seed = noise.Seed.Parameters(), fourth_coordinate = noise.FourthCoordinate,
                }).Called(noise, taps: source.Units))),
            ProceduralField.STMap stMap => WarpMaps.Encode(stMap, generated.Extent),
            ProceduralField.DensityLayer layer =>
                from noise in layer.Source.Parameters(layer.Time)
                from bend in layer.Warp is 0f ? default(metal_noise_source_parameters) : (layer.Source with { Basis = layer.WarpBasis }).Parameters(layer.Time)
                let vortex = layer.Vortex.IfNone(static () => VortexField.Default with { Radius = ShortSideLength.Create(0f) })
                select (Work)new Work.Kernel(Parameters.Of(bind => new imaging_density_picture {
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
                }).Called("imaging_density", 2L * noise.Units + (layer.Warp is 0f ? 0L : 6L * bend.Units))),
            ProceduralField.Flame { Shape: var shape } flame => Dispatch(
                bind => new Flame {
                    glow = bind(ColorKernels.Table(flame.Glow.Samples.AsSpan(), flame.Encoding.Transfer)), frame = flame.Frame, seed = flame.Seed.Parameters(),
                    width = shape.Width, height = shape.Height, root = (float)shape.Root, lean = flame.Lean, climb = flame.Climb, churn = flame.Churn,
                    fold = shape.Fold, stretch = shape.Stretch, octaves = shape.Folds.Parameters(), turbulence = shape.Turbulence, sway = shape.Sway,
                    sheet = (float)shape.Sheet, soot = shape.Soot, cooling = (float)shape.Cooling, slices = (uint)shape.Slices,
                },
                [], taps: (shape.Slices + 1L) * (3L + shape.Folds.Parameters().Folds)),
            ProceduralField.Embers { Style: var style } embers => Dispatch(
                bind => new Embers {
                    glow = bind(ColorKernels.Table(embers.Glow.Samples.AsSpan(), embers.Encoding.Transfer)), sparks = Scattering(embers.Sparks, bind), frame = embers.Frame, within = embers.Shares,
                    width = embers.Plume.Map(static shape => (float)shape.Width).IfNone(0f), height = embers.Plume.Map(static shape => (float)shape.Height).IfNone(1f),
                    lean = embers.Lean, streak = style.Streak, halo = (float)style.Halo, halo_reach = style.HaloReach, reflected = (float)style.Reflected,
                },
                [], taps: embers.Sparks.Cells),
            ProceduralField.Particles particles => Particles.Encode(particles, generated.Extent),
            ProceduralField.RampGradient gradient => Dispatch(
                new Ramp_gradient {
                    frame = gradient.Frame, extent = gradient.Extent, kind = gradient.Kind.Map(linear: Gradient_kind_code.linear, radial: Gradient_kind_code.radial,
                        angular: Gradient_kind_code.angular, box: Gradient_kind_code.box),
                },
                Summed(gradient.Colors, gradient.Encoding, WaveProfile.Saw)),
            ProceduralField.Stripes stripes => Striped(stripes),
            ProceduralField.CornerColors corners => new Work.Kernel(
                Parameters.Of(corners.Ease).Called(corners), [ColorKernels.Table(corners.Encoding, corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft)]),
            ProceduralField.ColorFieldLayer field => Dispatch(new Color_field_layer {
                falloff = field.Falloff, grain = field.Grain,
                hue = field.Hue, seed = field.Seed.Parameters(),
            }, [field.Points]),
            ProceduralField.Grid grid => Dispatch(grid.Lattice.Parameters(grid.Frame, grid.Seed.Parameters(),
                grid.Pattern.Map(lines: Grid_pattern_code.lines, checker: Grid_pattern_code.checker, brick: Grid_pattern_code.brick,
                    dots: Grid_pattern_code.dots, hexagon: Grid_pattern_code.hexagon, triangle: Grid_pattern_code.triangle), grid.ColorSpread),
                [ColorKernels.Table(grid.Encoding, grid.Line, grid.Cell, grid.Alternate)]),
            ProceduralField.ShapeLayer shape => Dispatch(shape.Parameters(shape.EdgeNoise.Parameters(), shape.Inverted.Flag),
                [shape.Distances, ColorKernels.Table(shape.Encoding, shape.Outline.Cons(shape.Fill.ToSeq()))]),
            ProceduralField.ShapeCopies copies => Interpreted(copies, copies.Field, Matrix3x2.Identity,
                    program => Parameters.Of(bind => new Shape_copies {
                        program = program, elements = Scattering(copies.Elements, plane => bind(plane)),
                        radius = copies.Radius, turn = copies.Turn, size_spread = copies.SizeSpread, thinness = copies.Thinness,
                        style = copies.Parameters(Matrix3x2.Identity, copies.EdgeNoise.Parameters(), copies.Inverted.Flag),
                    }), copies.Elements.Cells, [ColorKernels.Table(copies.Encoding, copies.Outline.Cons(copies.Fill.ToSeq()))]),
            ProceduralField.Bolt bolt =>
                from paths in PixelExtent.Validated((1 << ProceduralField.Bolt.Levels) + 1, int.CreateSaturating(1L + bolt.Branches))
                select (Work)Dispatch(new Bolt_field {
                    frame = bolt.Frame, gain = Gain(bolt.Glow),
                    reach = bolt.GlowReach,
                }, [new PixelPass.Kernel(new PixelKernel<Bolt_path>(bolt.Parameters()), [], paths)], taps: (long)paths.Width * paths.Height),
            ProceduralField.DamagedSignal signal => new Work.Kernel(
                Parameters.Of(bind => signal.Parameters(Scattering(signal.Blocks, plane => bind(plane)))).Called("imaging_glitch", taps: signal.Blocks.Cells + 3L * (long)Glitch_limit.smear), [signal.Codes]),
            ProceduralField.VideoReception video => Received(video),
            ProceduralField.DisplayResponse cells => Kernel(Media(cells.Response, "imaging_display_respond", 256L), [cells.Picture, .. cells.Prior.ToSeq()]),
            ProceduralField.DisplayWear worn => Kernel(Media(worn.Screen, "imaging_display_wear", 4L) with { Companion = Bytes(worn.Wear) }, [worn.Picture, .. worn.Prior.ToSeq()]),
            ProceduralField.DisplayFace display => Displayed(display, generated.Extent),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    private static byte[] Bytes<T>(T record) where T : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in record)).ToArray();

    private static PixelKernel Media<T>(T record, string entry, long taps) where T : unmanaged => new(typeof(ProceduralKernels).Assembly, entry, taps, Bytes(record));

    private static Fin<Work> Displayed(ProceduralField.DisplayFace display, PixelExtent extent) {
        Display_screen screen = display.Machine.Screen;
        Display_wall wall = screen.wall;
        (int columns, int rows) = wall.repeated is 0u ? (int.Max(1, (int)wall.columns), int.Max(1, (int)wall.rows)) : (1, 1);
        return from size in (screen.face with { size = new Vector2(screen.face.size.X * columns, screen.face.size.Y * rows) }).Halo()
               let reduced = (PixelPass)new PixelPass.Generated(size, new ProceduralField.DisplayResponse(display.Picture))
               let halo = Seq(0u, 1u).Fold(reduced, (held, axis) => new PixelPass.Kernel(
                   Media(screen, "imaging_display_halo", 64L) with { Constants = [((int)MediaTypes.display_constant_halo_axis, axis)] }, [held], size))
               from shown in display.Machine switch {
                   DisplayMachine.Tube { Set: var tube } =>
                       from beams in PixelExtent.Validated(extent.Width, int.CreateSaturating(2L * tube.lines * rows))
                       from loads in PixelExtent.Validated(columns, size.Height)
                       from line in PixelExtent.Validated(1, (size.Height + rows - 1) / rows)
                       from lanes in PixelExtent.Validated((int)MediaTypes.display_supply_lanes, 1)
                       let load = new PixelPass.Kernel(Media(tube, "imaging_tube_supply", 16L * size.Height) with { Block = Some(line), Group = Some(lanes) }, [reduced], loads)
                       select Viewed(tube, "imaging_tube_face", 24L, [halo, load], picture => new PixelPass.Kernel(Media(tube, "imaging_tube_beam", 24L), [picture, load], beams)),
                   DisplayMachine.Panel { Set: var panel } =>
                       from lit in PixelPass.Table([Vector4.One])
                       from zones in panel.backlight is { columns: > 0u, rows: > 0u } light
                           ? PixelExtent.Validated((int)light.columns, (int)light.rows).Map(PixelPass (PixelExtent cells) => new PixelPass.Kernel(KernelPrograms.Unary("imaging_panel_zones", 256L), [reduced], cells))
                           : Fin.Succ(lit)
                       select Viewed(panel, "imaging_panel_face", 4L * long.Max(panel.screen.layout.count, 1L), [halo, zones], identity, Some(lit)),
               }
               select shown;

        Work Viewed<T>(T machine, string entry, long taps, Seq<PixelPass> beside, Func<PixelPass, PixelPass> plane, Option<PixelPass> wallPaint = default) where T : unmanaged {
            PixelPass light = plane(display.Picture);
            return new Work.Kernel(Parameters.Of(machine).Called(entry, taps) with { Companion = Parameters.Of(display.View).Bytes },
                [light, .. beside, display.Prior.Map(plane).IfNone(light), display.Dose.IfNone(KernelPrograms.Clear), .. wallPaint.Map(paint => display.Wall.IfNone(paint)).ToSeq(), .. display.Tile.ToSeq()]);
        }
    }

    private sealed record SignalStage(string Entry, Video_wiring Wiring, long Taps, byte[] Record, Video_drive Drive = Video_drive.none, bool Whole = false);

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
               from line in PixelExtent.Validated(signal.Width, 1)
               from phaseLanes in PixelExtent.Validated((int)MediaTypes.video_phase_lanes, 1)
               from lanes in PixelExtent.Validated((int)MediaTypes.video_lanes, 1)
               from pair in PixelExtent.Validated(2, 1)
               from pulses in PixelExtent.Validated(2, signal.Height)
               from timing in PixelExtent.Validated(3, signal.Height)
               from one in PixelExtent.Validated(1, 1)
               let source = Scanned(path.camera, [video.Picture, .. video.Following.ToSeq()], signal)
               let received = stages.Map(static (stage, index) => (Stage: stage, Place: (uint)index + 1u)).Fold(source, (held, row) => new PixelPass.Kernel(
                   Media(Sent(row.Stage.Wiring, row.Place), row.Stage.Entry, row.Stage.Taps) with {
                       Companion = row.Stage.Record,
                       Block = Some(row.Stage.Whole ? line : lanes),
                       Group = Some(row.Stage.Whole ? phaseLanes : lanes),
                   }, [held, .. Driving(row.Stage.Drive, signal).ToSeq()], signal))
               let measured = new PixelPass.Kernel(Media(Sent(last, 0u), "imaging_video_measure", 2048L) with { Block = Some(pair), Group = Some(lanes) }, [received], pulses)
               let locked = new PixelPass.Kernel(
                   Media(Sent(last, 0u), "imaging_video_lock", 8L * signal.Height) with { Companion = Bytes(path.receiver), Block = Some(timing), Group = Some(one) }, [measured], timing)
               select (Work)Kernel(Media(Sent(last, 0u), "imaging_video_sweep", 8L) with { Companion = Bytes(path.receiver) }, [received, locked]);

        Video_signal Sent(Video_wiring wires, uint place) => new() { standard = path.standard, wiring = wires, frame = frame, place = place, seed = path.seed };

        PixelPass Scanned(Video_camera camera, Seq<PixelPass> pictures, PixelExtent signal)
            => new PixelPass.Kernel(Media(Sent(Video_wiring.component, 0u), "imaging_video_scan", 16L) with { Companion = Bytes(camera) }, pictures, signal);

        Option<PixelPass> Driving(Video_drive drive, PixelExtent signal)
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
                ? [new("imaging_video_phase", wires, 32L, [], Whole: true), new("imaging_video_encode", wires, 64L, [])]
                : [new("imaging_video_encode", wires, 64L, [])];

        static Seq<SignalStage> Decoded(Video_decoder decoder, Video_wiring wires)
            => [new("imaging_video_demodulate", wires, 96L, Bytes(decoder)), new("imaging_video_decode", wires, 96L, Bytes(decoder))];

        static Seq<SignalStage> Crossing(Video_link link)
            => (Bends(link.patch) ? Seq(new SignalStage("imaging_video_patch", link.channel.wiring, 32L, Bytes(link.patch), link.drive)) : [])
                + (Disturbs(link.channel) ? Seq(new SignalStage("imaging_video_transmit", link.channel.wiring, 48L, Bytes(link.channel))) : []);

        Seq<SignalStage> Copying(Video_link link)
            => Rewired(link.tape.input, link.channel.wiring, Video_wiring.component)
                + Seq(new SignalStage("imaging_tape_record", Video_wiring.component, 96L, Bytes(link.tape), link.drive), new SignalStage("imaging_tape_play", Video_wiring.component, 192L, Bytes(link.tape), link.drive));

        static bool Bends(Video_patch patch)
            => (patch.gain, patch.bias, patch.fold, patch.smear, patch.oscillator, patch.mix, patch.product, patch.key_width, patch.pull) is not (0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f);

        static bool Disturbs(Video_channel channel)
            => (channel.loss, channel.carrier_noise, channel.noise, channel.bandwidth, channel.echo, channel.beat, channel.hum) is not (0f, 0f, 0f, 0f, 0f, 0f, 0f);
    }

    private static Work Selected(PixelPass input, Seq<Parameters> terms)
        => new Work.Kernel(Parameters.Of(new Selection { terms = (uint)terms.Count }).Record(terms).Called("imaging_selection", terms.Count), [input]);

    private static Seq<Parameters> Ramp(ProceduralField.GeometryKey key) {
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
        return Parameters.Of(new Selection_term { key = rising, share = 1f }).Cons(key.Depth.Filter(_ => key.Axis.IsSome).ToSeq().Map(static depth => Parameters.Of(bind => new Selection_term {
            key = new Selection_key { picture = bind(depth), measure = Selection_measure.distance, low = float.NegativeInfinity, high = float.PositiveInfinity },
            join = Selection_join.intersect, share = 1f,
        })));
    }

    private static float Stops(float light) => float.IsFinite(light) ? float.Log2(float.Max(light, 1e-6f)) : light;

    internal static KernelDispatch NormalDispatch(ProceduralField.Normals normals)
        => Parameters.Of(new metal_normals_parameters {
            seed = normals.Seed.Parameters(),
            has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0),
        }).Called(normals);

    private static Work.Kernel Marched(ProceduralField.Rays rays, PixelExtent extent) {
        Anchor_parameters anchor = Anchored(rays.Anchor);
        PixelPass light = rays.Occluders.Map<PixelPass>(depth =>
            new PixelPass.Kernel(new PixelKernel<Ray_occlusion>(new Ray_occlusion { anchor = anchor }), [rays.Light, depth], extent)).IfNone(rays.Light);
        return Dispatch(new Ray_march {
            anchor = anchor, seed = rays.Seed.Parameters(), reach = rays.Reach, jitter = rays.Jitter,
            gain = rays.Strength, falloff = rays.Falloff, samples = (uint)rays.Samples, density = 1f,
        }, [light, ColorKernels.Table(rays.Encoding, rays.Tint)], taps: rays.Samples);
    }

    private static Fin<Work> Sites(ProceduralField.MosaicSites mosaic, PixelExtent extent) {
        Mosaic_sites parameters = new() {
            pitch = mosaic.Pitch, cells = mosaic.Sites.Parameters(), seed = mosaic.Seed.Parameters(),
            finish = mosaic.Finish(),
        };
        return (mosaic.Sites switch {
            NoiseBasis.Voronoi { Noise: { Smoothness: 0f, Octaves.Detail: 0f } sites }
                when mosaic.Pitch >= 1f && sites.Dimensions == NoiseDimensions.Two && sites.Feature == VoronoiFeature.F1 => SiteMeans(sites),
            NoiseBasis.Perlin or NoiseBasis.Voronoi or NoiseBasis.Gabor or NoiseBasis.Magic or NoiseBasis.Wave or NoiseBasis.White or NoiseBasis.Shard =>
                ProceduralField.CellMeans.Fit(mosaic.Input, extent, mosaic.Pitch, mosaic.Pitch).Map(static mean => (Mean: (PixelPass)mean, Search: 1L)),
        }).Map<Work>(averages => Dispatch(parameters, [mosaic.Input, averages.Mean, ColorKernels.Table(mosaic.Encoding, mosaic.GroutColor)], averages.Search));

        Fin<(PixelPass Mean, long Search)> SiteMeans(VoronoiNoise sites) {
            double reach = sites.NearestSiteReach;
            int margin = (int)double.Ceiling(reach + sites.Randomness) + 1;
            long searchSide = (long)double.Ceiling(2d * reach + sites.Randomness) + 1L;
            long search = sites.Randomness is 0f ? 1L : 9L + searchSide * searchSide;
            double finePitch = mosaic.Pitch / 4d;
            return from grid in PixelExtent.Validated(Count(extent.Width), Count(extent.Height))
                   from fine in ProceduralField.CellMeans.Fit(mosaic.Input, extent, finePitch, finePitch)
                   let samples = Samples(fine.Extent.Width, extent.Width) * Samples(fine.Extent.Height, extent.Height)
                   select ((PixelPass)new PixelPass.Kernel(new PixelKernel<Mosaic_sites>(parameters) with { Entry = "mosaic_site_means", Taps = samples * (4L + search) },
                       [mosaic.Input, fine.Extent == extent ? mosaic.Input : fine], grid), 3L + search);

            int Count(int pixels) => (int)float.Ceiling(1f / (mosaic.Pitch / pixels)) + 2 * margin;

            long Samples(int fine, int pixels) => long.Clamp((long)double.Ceiling(2d * reach * mosaic.Pitch / pixels * fine), 1L, 10L);
        }
    }

    private static Work.Kernel Striped(ProceduralField.Stripes stripes) {
        (double sine, double cosine) = double.SinCos(stripes.Bend.Radians);
        return Dispatch(
            new Stripe_layer {
                frame = stripes.Frame, bend = new Vector2((float)cosine, (float)sine), wavelength = stripes.Wavelength, start = stripes.Start, radial = stripes.Radial,
            },
            Summed(stripes.Colors, stripes.Encoding, stripes.Profile, stripes.Duty));
    }

    private static Fin<PixelPass> Visible(ProceduralField.Flare flare, PixelExtent extent)
        => flare.Occluders.Traverse(depth => {
            float radius = (float)flare.OcclusionRadius.Match(Some: length => length.Pixels(extent), None: () => (double)flare.HotspotSize * extent.ShortSide);
            int side = int.CreateSaturating(double.Ceiling(2d * radius) + 1d);
            return PixelExtent.Validated(side, side).Bind(size => Resampling.Summed(new PixelPass.Kernel(
                new PixelKernel<Flare_occlusion>(new Flare_occlusion { anchor = Anchored(flare.Anchor), radius = radius }), [depth], size), size));
        }).As().Map(visibility => visibility.IfNone(Clear));

    private static Anchor_parameters Anchored(LightAnchor anchor)
        => anchor switch {
            LightAnchor.Screen screen => new Anchor_parameters { position = screen.Position },
            LightAnchor.Projected projected => new Anchor_parameters { camera = projected.Camera.Parameters(), target = projected.Target, projected = 1u },
        };

    private static float Gain(Option<float> exposure) => exposure.Map(static held => float.Exp2(held)).IfNone(0f);

    private static Seq<PixelPass> Summed(RampTable ramp, ColorEncoding encoding, WaveProfile profile, float duty = 0.5f) {
        PixelPass bins = new PixelPass.Kernel(
            new PixelKernel<Ramp_bins>(new Ramp_bins { profile = profile.Code, offset = ramp.Sampling.Offset, duty = duty }),
            [ColorKernels.Table(ramp.Samples.AsSpan(), encoding.Transfer)], s_rampBins);
        PixelPass within = new PixelPass.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true));
        PixelPass totals = new PixelPass.Kernel(Unary("ramp_totals"), [bins, within], s_rampBlocks);
        return [bins, within, totals, new PixelPass.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false))];
    }

    private static Fin<Work> Interpreted(
        ProceduralField field, DistanceField region, Matrix3x2 frame, Func<metal_field_program_parameters, Parameters> record,
        long samples = 1L, Seq<PixelPass> inputs = default)
        => from program in DistanceProgram.Encode(region, frame, record)
           select (Work)new Work.Kernel(program.Record.Called(field, taps: samples * program.Instructions), inputs);
}
