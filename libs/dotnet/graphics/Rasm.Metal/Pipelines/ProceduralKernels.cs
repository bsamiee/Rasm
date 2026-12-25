using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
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
    internal static Fin<PixelTable> Quadrature { get; } = PixelTable.Row([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))]);
    private static readonly SortOrder s_descending = SortOrder.Keyed.Validated(0, @descending: true).ThrowIfFail();
    private static readonly metal_noise_source_parameters s_glint =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, NoiseBasis.Perlin.Plain.Noise.Octaves, 0f, Fractal.Fbm, 0f, 1f)).Parameters();

    // --- [FIELDS]

    internal static Fin<Work> Generated(PixelPass.Generated generated)
        => (generated.Field switch {
            Enhancement filter => EffectKernels.Encode(filter, generated.Extent),
            Reprojection projected => EffectKernels.Encode(projected, generated.Extent),
            Finishing finishing => EffectKernels.Encode(finishing),
            Drafting drawing => EffectKernels.Encode(drawing),
            Shading shade => EffectKernels.Encode(shade, generated.Extent),
            Matching match => EffectKernels.Encode(match, generated.Extent),
            Printing print => Impressions.Encode(print, generated.Extent),
            ProceduralField.Fog fog =>
                from noise in fog.Variation is 0f ? default(metal_noise_source_parameters) : fog.Source.Parameters(fog.Time)
                select (Work)Dispatch(bind => new Fog_layer {
                    density = fog.Density.Parameters(bind), falloff = fog.Falloff, up = fog.Up, sun = fog.Sun, glow = fog.Glow, forward = fog.Forward,
                    lens = fog.Lens.Parameters(), noise = noise, frame = fog.Frame, seed = fog.Seed.Parameters(),
                    start = fog.Extinction.Start, extinction = 1f / fog.Extinction.AttenuationLength,
                    cutoff = fog.Extinction.Cutoff.IfNone(float.PositiveInfinity), variation = fog.Variation,
                }, [ColorKernels.Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer), fog.Depth], taps: 1L + (long)float.Ceiling(noise.octaves.detail)),
            ProceduralField.Starfield { Settings: var sky, Stars: var stars } starfield =>
                from nebula in sky.UsesNebulaNoise ? sky.Nebula.Parameters(stars.Elements.Time) : default(metal_noise_source_parameters)
                from dust in (sky.Dust > 0f ? sky.DustNoise : default).Traverse(source => source.Parameters(stars.Elements.Time)).As()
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
                    nebula = nebula, frame = starfield.Frame, within = starfield.Shares, star_colors = (uint)starfield.StarColors.Samples.Length,
                    nebula_density = sky.NebulaDensity, nebula_gain = Gain(sky.NebulaExposure), dust = sky.Dust, dimming = 1f - float.Exp2(sky.SkyExposure),
                    dust_noise = dust.IfNone(nebula), nebula_mask = starfield.NebulaMask.Map(bind).IfNone(default(metal_table_texture)),
                    dust_mask = starfield.DustMask.Map(bind).IfNone(default(metal_table_texture)), dust_band = sky.DustBand,
                    extinction = sky.Extinction, nebula_power = sky.NebulaPower, nebula_alignment = sky.NebulaAlignment, dust_alignment = sky.DustAlignment,
                }, [ColorKernels.Table([.. starfield.StarColors.Samples, .. starfield.NebulaColors.Samples], starfield.Encoding.Transfer)], taps: Populations.Taps(stars)),
            ProceduralField.InstrumentSpread { Instrument: var pupil } => new Work.Kernel(Parameters.Of(new star_instrument {
                wavelength = pupil.Bands * 1e-9f, bandwidth = pupil.Bandwidth, aperture = (float)pupil.Aperture.Meters, obstruction = pupil.Obstruction,
                edge_angle = (float)pupil.EdgeAngle.Radians, edges = (uint)pupil.Edges, vanes = (uint)pupil.Vanes, vane_width = (float)pupil.VaneWidth.Meters,
                vane_angle = (float)pupil.VaneAngle.Radians, field = (float)pupil.Field.Radians, samples = (uint)pupil.Samples,
            }).Called("star_instrument_spread", (long)pupil.Samples * pupil.Samples * (4L + pupil.Vanes + pupil.Edges))),
            ProceduralField.InstrumentReach reach => new Work.Kernel(Parameters.NoArguments.Called("star_instrument_reach", generated.Extent.Width), [reach.Instrument]),
            ProceduralField.FilmTable film => Films.Table(film),
            ProceduralField.ScatterSites sites => Work.Draw((sites, generated.Extent), new TensorImage(generated.Extent), Populations.Relaxed),
            ProceduralField.PopulationLayer population => population.Outline.Match(
                Some: outline => Interpreted(population, outline, Matrix3x2.Identity, program => Parameters.Of(bind => Populations.Layer(population, plane => bind(plane), program)),
                    Populations.Taps(population.Points), [ColorKernels.Table(population.Colors.Samples.AsSpan(), population.Encoding.Transfer)]),
                None: () => Dispatch(bind => Populations.Layer(population, bind, default), [ColorKernels.Table(population.Colors.Samples.AsSpan(), population.Encoding.Transfer)],
                    taps: Populations.Taps(population.Points))),
            ProceduralField.SkyProfile profile => SkyProfile(profile, generated.Extent),
            ProceduralField.SkyKey sky => SkyMatte(sky, generated.Extent),
            ProceduralField.LevelKey level => Fault.Unless(level.Softness is >= 0f and < float.PositiveInfinity, ImagingReason.Range, level.Softness)
                .Map<Work>(_ => Dispatch(new Level_key {
                    luminance = level.Channel is EdgeSource.Luma luma ? luma.Working.Luminance : Vector3.Zero,
                    low = level.Levels.Low, high = level.Levels.High, channel = level.Channel.Code(),
                    softness = level.Softness * level.Channel.Code() switch {
                        Level_channel_code.hue => 0.125f,
                        Level_channel_code.saturation or Level_channel_code.alpha => 0.25f,
                        _ => 0.75f,
                    },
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
            ProceduralField.CellMeans means => Work.Draw((Means: means, generated.Extent), new TensorImage(generated.Extent),
                static (scope, state, destination) =>
                    from source in scope.Image(state.Means.Input)
                    from size in IO.lift(source.Dimensions)
                    from averaged in scope.Dispatch(Named(state.Means), destination, [source], EffectKernels.FootprintReads(size, state.Extent))
                    select averaged),
            ProceduralField.MosaicCells mosaic =>
                from means in ProceduralField.CellMeans.Fit(mosaic.Input, generated.Extent, mosaic.Cell, mosaic.Cell)
                select (Work)new Work.Kernel(
                    Parameters.Of(new Mosaic_finish { grout = mosaic.Grout, bevel = mosaic.Bevel, light = mosaic.Light }).Called(mosaic),
                    [mosaic.Input, means, ColorKernels.Table(mosaic.Encoding, mosaic.GroutColor)]),
            ProceduralField.MosaicSites mosaic => Sites(mosaic, generated.Extent),
            ProceduralField.Halftone halftone => Dispatch(new Halftone_plates {
                cyan = halftone.Cyan.Frame(halftone.Pitch), magenta = halftone.Magenta.Frame(halftone.Pitch),
                yellow = halftone.Yellow.Frame(halftone.Pitch), key = halftone.Key.Frame(halftone.Pitch),
                luminance = halftone.Encoding.Gamut.Luminance, cross_onset = halftone.CrossOnset, spot = halftone.Spot.Code(),
                separation = halftone.Separation.Map(mono: Separation_code.mono, process: Separation_code.process),
                dot_gain = halftone.DotGain, black_replacement = halftone.BlackReplacement, ink_limit = halftone.InkLimit, ink_gamma = halftone.InkGamma,
                center_offset = halftone.CenterOffset,
                inks = new() {
                    cyan = halftone.Encoding.Gamut.Linear(halftone.CyanInk).AsVector3(), magenta = halftone.Encoding.Gamut.Linear(halftone.MagentaInk).AsVector3(),
                    yellow = halftone.Encoding.Gamut.Linear(halftone.YellowInk).AsVector3(),
                },
            },
                [halftone.Input, ColorKernels.Table(halftone.Encoding, halftone.Ink.Cons(halftone.Paper.ToSeq()))]),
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
                        tiles.Input, atlas, means, new PixelPass.Kernel(Unary("glyph_ranks"), [atlasMeans], ranks),
                        ColorKernels.Table(tiles.Encoding, tiles.Text, tiles.Background),
                    ]),
            ProceduralField.DepthMeters depth => Dispatch(new Depth_meters { meters = depth.Meters }, [depth.Distances]),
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
                    bar_fall = flare.BarFalloff, ghost_spacing = flare.GhostSpacing,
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
            }).Called(scattered, taps: 9L * scattered.Elements.Places.Levels)),
            ProceduralField.Focus focus => Interpreted(focus, focus.Region, focus.Frame, header =>
                Parameters.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap })),
            ProceduralField.Spread spread => spread.Function switch {
                PointSpread.Veiling veiling => Work.Draw((veiling, generated.Extent), Fourier.Layout(generated.Extent), Fourier.Veiled),
                PointSpread.Diffraction diffraction => Work.Draw((diffraction, generated.Extent), Fourier.Layout(generated.Extent), Fourier.Diffracted),
                PointSpread.Bokeh bokeh => Dispatch(new Defocus_spread {
                    block = new Spread_block { width = generated.Extent.Width, height = generated.Extent.Height },
                    pupil = new Lens_pupil { iris = bokeh.Iris.Parameters(), axial_color = (float)bokeh.Fringe }, radii = bokeh.Radii,
                }, []),
            },
            ProceduralField.Surface surface => (surface.Glass, new Surface_parameters { scale = surface.Scale, seed = surface.Seed.Parameters() }) switch {
                (GlassSurface.Raindrops rain, _) => surface.Drops.ToFin(Fault.Of(MetalReason.Missing, rain))
                .Map<Work>(placed => new Work.Kernel(Parameters.Of(bind => new Surface_raindrops_parameters {
                    elements = Scattering(placed, plane => bind(plane)), variation = rain.Variation, softness = rain.Softness, lens = rain.Lens,
                    trails = rain.Trails, direction = (float)rain.Direction.Radians, length = rain.Length,
                }).Called(surface, rain, 9L * placed.Places.Levels))),
                (GlassSurface.Frosted frosted, var header) => new Work.Kernel(
                    Parameters.Of(new Surface_frosted_parameters { surface = header, octaves = frosted.Octaves.Parameters() }).Called(surface, frosted)),
                (GlassSurface.Blocks or GlassSurface.Canvas or GlassSurface.TinyLens, var header) => new Work.Kernel(Parameters.Of(header).Called(surface, surface.Glass)),
            },
            ProceduralField.Glyphs glyphs => Fault.Unless(generated.Extent == glyphs.Extent, MetalReason.Mismatch, (generated.Extent, glyphs.Extent))
                .Map(_ => Work.Draw(glyphs, new TensorImage(glyphs.Extent), CoreImageRendering.Glyphs)),
            ProceduralField.Noise noise => noise.Source.Parameters(noise.Time, noise.FourthCoordinate).Map<Work>(source => new Work.Kernel(
                Parameters.Of(new metal_noise_parameters {
                    source = source, frame = noise.Frame, seed = noise.Seed.Parameters(), fourth_coordinate = noise.FourthCoordinate,
                }).Called(noise))),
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
                    [ColorKernels.Table([.. layer.Colors.Samples, .. layer.Glow.ToSeq().Bind(static ramp => toSeq(ramp.Samples))], layer.Encoding.Transfer)]),
            ProceduralField.Particles particles => Particled(particles, generated.Extent),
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
                    }), 9L * copies.Elements.Places.Levels, [ColorKernels.Table(copies.Encoding, copies.Outline.Cons(copies.Fill.ToSeq()))]),
            ProceduralField.Bolt bolt =>
                from paths in PixelExtent.Validated((1 << ProceduralField.Bolt.Levels) + 1, int.CreateSaturating(1L + bolt.Branches))
                select (Work)Dispatch(new Bolt_field {
                    frame = bolt.Frame, gain = Gain(bolt.Glow),
                    reach = bolt.GlowReach,
                }, [new PixelPass.Kernel(new PixelKernel<Bolt_path>(bolt.Parameters()), [], paths)], taps: (long)paths.Width * paths.Height),
            ProceduralField.GlitchOffsets offsets => Dispatch(bind => offsets.Parameters(Scattering(offsets.Blocks, bind)), []),
            ProceduralField.GlitchCorruption corruption => Dispatch(bind => corruption.Parameters(Scattering(corruption.Blocks, bind)), [corruption.Planes]),
            ProceduralField.VideoReception video => Received(video, generated.Extent),
            ProceduralField.TubeFace tube =>
                from halo in Halo(tube.Picture, tube.Tube.face)
                from beams in PixelExtent.Validated(generated.Extent.Width, checked(2 * (int)tube.Tube.lines))
                select (Work)Kernel(Media(tube.Tube, "tube_face", 24L), [new PixelPass.Kernel(Media(tube.Tube, "tube_beam", 24L), [tube.Picture], beams), halo]),
            ProceduralField.PanelFace panel =>
                from halo in Halo(panel.Picture, panel.Panel.face)
                select (Work)Kernel(Media(panel.Panel, "panel_face", 4L * long.Max(panel.Panel.layout.count, 1L)), [panel.Picture, halo]),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    private static PixelKernel Media<T>(T record, string entry, long taps) where T : unmanaged
        => new(typeof(ProceduralKernels).Assembly, entry, MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in record)).ToArray()) { Taps = taps };

    private static Fin<PixelPass> Halo(PixelPass picture, Display_face face)
        => face.Halo.Map(PixelPass (size) => new PixelPass.Kernel(Media(face, "display_halo_down", 64L), [new PixelPass.Kernel(Media(face, "display_halo_across", 64L), [picture], size)], size));

    private static Fin<Work> Received(ProceduralField.VideoReception video, PixelExtent extent) {
        Video_path path = video.Path;
        return from copies in Fault.Unless(video.Copies >= 0, ImagingReason.Range, video.Copies).Map(_ => path.tape.deviation > 0f ? video.Copies : 0)
               from line in PixelExtent.Validated(extent.Width, 1)
               let copied = toSeq(Range(0, copies)).Map(copy => path with { generation = path.generation + (uint)copy })
                   .Fold(Step(path, video.Picture, ("video_scan", 4L)), static (signal, copy) => (Signal: signal, Path: copy), Taped)
               let modulated = path is { standard.carrier.system: Video_color_system.secam, wiring: not Video_wiring.component }
                   ? new PixelPass.Kernel(Media(path, "video_phase", extent.Width) with { Block = Some(line) }, [copied], extent)
                   : copied
               let decoded = Seq(("video_encode", 96L), ("video_transmit", 24L), ("video_demodulate", 64L), ("video_decode", 64L)).Fold(modulated, (signal, stage) => Step(path, signal, stage))
               select (Work)Kernel(Media(path, "video_synchronize", 16L), [decoded]);
    }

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
            gain = rays.Strength, falloff = rays.Falloff, samples = (uint)rays.Samples,
        }, [light, ColorKernels.Table(rays.Encoding, rays.Tint)], taps: rays.Samples);
    }

    private static Fin<Work> Sites(ProceduralField.MosaicSites mosaic, PixelExtent extent) {
        Mosaic_sites parameters = new() {
            pitch = mosaic.Pitch, cells = mosaic.Sites.Parameters(), seed = mosaic.Seed.Parameters(),
            finish = new Mosaic_finish { grout = mosaic.Grout, bevel = mosaic.Bevel, light = mosaic.Light },
        };
        return (mosaic.Sites switch {
            NoiseBasis.Voronoi { Noise: { Smoothness: 0f, Octaves.Detail: 0f } sites }
                when mosaic.Pitch >= 1f && sites.Dimensions == NoiseDimensions.Two && sites.Feature == VoronoiFeature.F1 => SiteMeans(sites),
            NoiseBasis.Perlin or NoiseBasis.Voronoi or NoiseBasis.Gabor or NoiseBasis.Magic or NoiseBasis.Wave or NoiseBasis.White =>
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

    private static Fin<Work> Particled(ProceduralField.Particles particles, PixelExtent extent) {
        Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> lattices = particles.Lattices(extent);
        bool emitted = particles.Emitter.Z > 0f;
        bool windy = particles.Turbulence is not 0f && particles.Eddy > 0f;
        bool stationary = !windy && particles.Velocity == Vector2.Zero && particles.Gravity is 0f && particles.Twinkle is 0f
            && (!particles.Covering || particles.Incandescence <= 0f || particles.Fade is 0f);
        double frame = (double)extent.Width / extent.ShortSide;
        long candidates = long.CreateSaturating(lattices.Sum(held => held.Window.W * (emitted ? held.Window.Z
            : double.Clamp(held.Window.Z + 1d - double.Floor(frame / held.Window.X), 1d, held.Window.Z))));
        metal_noise_source_parameters wind = particles.Wind.Parameters();
        return from motes in PixelExtent.Validated(int.CreateSaturating(lattices.Sum(static held => (double)held.Window.Z * held.Window.W)),
            (extent.Height - 1) / ProceduralField.Particles.Band + 1)
               from lattice in PixelTable.Row(lattices.Bind(static held => Seq(held.Window, held.Travel, held.Slice)).AsSpan())
               from nodes in PixelTable.Row([.. particles.Nodes.Map(static node => new Vector4(node, 0f, 0f))])
               from quadrature in Quadrature
               from block in PixelExtent.Validated(1, 5)
               from planes in PixelExtent.Validated(motes.Width, block.Height * motes.Height)
               let placement = lattices.Count + (windy ? (particles.Shutter > 0d ? 4L : 2L) * (1L + (long)float.Ceiling(wind.octaves.detail)) : 0L)
               let arcs = (particles.Gravity is 0f ? 1L : 2L) * (emitted ? 2L : 1L)
               let paints = particles.Shutter is 0d ? 1L : arcs * (stationary ? 1L : nodes.Width)
               let field = new PixelPass.Kernel(Parameters.Bound(
                   (Func<PixelPass, metal_table_texture> bind) => new Dust_field { particles = Layered(bind), width = (uint)extent.Width, height = (uint)extent.Height },
                   (value, reads) => new PixelKernel<Dust_field>(value) { Taps = placement, Block = Some(block), Tables = [lattice], Planes = reads }), [], planes)
               let bounds = new PixelPass.Filtered(field, new ImageFilter.Crop(new Rectangle(0, 0, motes.Width, motes.Height)))
               select (Work)Dispatch(Layered,
                   [
                       new PixelPass.Sorted(bounds, s_descending),
                       ColorKernels.Table([.. particles.Colors.Samples, .. particles.Coating.Samples, .. particles.Glow.Samples], particles.Encoding.Transfer),
                       field,
                   ], taps: motes.Width + candidates * (block.Height - 1L + paints), tables: [nodes, quadrature]);

        Particle_layer Layered(Func<PixelPass, metal_table_texture> bind)
            => new() {
                wind = wind, glint = s_glint, elements = Scattering(particles.Elements, bind),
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
        => flare.Occluders.Traverse(depth => {
            float radius = (float)flare.OcclusionRadius.Match(Some: length => length.Pixels(extent), None: () => (double)flare.HotspotSize * extent.ShortSide);
            int side = int.CreateSaturating(double.Ceiling(2d * radius) + 1d);
            return PixelExtent.Validated(side, side).Bind(size => EffectKernels.AreaMean(new PixelPass.Kernel(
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
            new PixelKernel<Ramp_bins>(new Ramp_bins { profile = profile.Code(), offset = ramp.Sampling.Offset, duty = duty }),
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

    // --- [SKY]

    private static Fin<Work> SkyProfile(ProceduralField.SkyProfile profile, PixelExtent extent)
        => Fault.Unless(profile.Band is > 0f and <= 1f, ImagingReason.Range, profile.Band)
            .Map<Work>(_ => new Work.Kernel(Parameters.Of(new Sky_profile { band = profile.Band }).Called(profile) with {
                Block = (extent.Width, extent.Height),
                GroupLimit = Some(new MTLSize((nint)InternalMetalTypes.sky_profile_threads, 1, 1)),
                WorkUnits = InternalMetalTypes.sky_profile_threads * (4L + 2L + 4L * 5L),
            }, [profile.Input]));

    private static Fin<Work> SkyMatte(ProceduralField.SkyKey sky, PixelExtent frame)
        => from retention in Fault.Unless(sky.ReachRetention is >= 0f and <= 1f, ImagingReason.Range, sky.ReachRetention)
           let step = 1 + frame.ShortSide / PixelExtent.Reference.ShortSide
           from extent in PixelExtent.Validated(frame.Width / step, frame.Height / step)
           let stride = (int)InternalMetalTypes.sky_coarse_stride
           from coarseExtent in PixelExtent.Validated((extent.Width - 1) / stride + 1, (extent.Height - 1) / stride + 1)
           let source = extent == frame ? sky.Input : new PixelPass.Filtered(sky.Input, new ImageFilter.Scale(extent, Sampling.Linear))
           let key = new PixelPass.Kernel(Unary("sky_key", 5L), [source, sky.Profile], extent)
           let coarse = new PixelPass.Kernel(
               Unary("sky_coarse", (long)int.Min(extent.Width, stride + 2) * int.Min(extent.Height, stride + 2)), [key], coarseExtent)
           from row in PixelExtent.Validated(coarseExtent.Width, 1)
           from column in PixelExtent.Validated(1, coarseExtent.Height)
           let scans = Seq((Axis: 2u, Line: column), (Axis: 0u, Line: row), (Axis: 1u, Line: row), (Axis: 3u, Line: column)).Map(scan =>
               new PixelKernel<Sky_sweep>(new Sky_sweep { axis = scan.Axis, retention = sky.ReachRetention }) {
                   Block = Some(scan.Line), Taps = 3L * scan.Line.Width * scan.Line.Height,
               }).Strict()
           let empty = new PixelPass.Point(coarse, new ColorTransform.Affine(Matrix4x4.CreateScale(0f)))
           let reached = (scans + scans).Fold(empty, (PixelPass prior, PixelKernel<Sky_sweep> scan) => new PixelPass.Kernel(scan, [coarse, prior], coarseExtent))
           let matte = new PixelPass.Kernel(Unary("sky_matte", 56L), [source, key, reached], extent)
           select (Work)Kernel(Unary("sky_refine", 9L), [sky.Input, matte]);
}
