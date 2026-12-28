using System.Numerics;
using Rasm.Imaging;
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
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Vectors;
using static Rasm.Metal.Pictures.KernelRecord;
using static Rasm.Metal.Pipelines.PixelKernels;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProceduralKernels {
    private static readonly PixelExtent s_rampBins = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelExtent s_rampBlocks = PixelExtent.Validated(8, 8).ThrowIfFail();

    // --- [FIELDS]

    internal static Fin<Work> Generated(Picture.Generated generated)
        => (generated.Field switch {
            ProceduralField.DepthVeil veil => new Work.Kernel(KernelRecord.Of(new Depth_veil { density = veil.Density }).Called(ShaderFunction.ImagingDepthVeil), [veil.Distances]),
            Reprojection projected => Reprojections.Encode(projected, generated.Extent),
            Finishing finishing => Restoration.Encode(finishing, generated.Extent),
            Drafting drawing => Surfaces.Encode(drawing, generated.Extent),
            ProceduralField.SkyView sky => Atmospheres.Encode(sky, generated.Extent),
            ProceduralField.Fog fog => Atmospheres.Encode(fog, generated.Extent),
            ProceduralField.Volumes volumes => LitVolumes.Encode(volumes, generated.Extent),
            ProceduralField.Weather weather => Storms.Encode(weather, generated.Extent),
            ProceduralField.WetPane pane => Storms.Encode(pane, generated.Extent),
            ProceduralField.Slice slice => Atmospheres.Encode(slice, generated.Extent),
            Shading shade => Surfaces.Encode(shade, generated.Extent),
            Matching match => ColorMatching.Encode(match, generated.Extent),
            Printing print => Impressions.Encode(print, generated.Extent),
            Tiling tiles => Tilings.Encode(tiles, generated.Extent),
            DrawnVectors drawn => VectorPicture.Lowered(drawn),
            ProceduralField.Starfield stars => Starfields.Encode(stars, generated.Extent),
            ProceduralField.InstrumentSpread { Instrument: var pupil } => new Work.Kernel(KernelRecord.Of(new star_instrument {
                wavelength = pupil.Bands * 1e-9f, bandwidth = pupil.Bandwidth, aperture = (float)pupil.Aperture.Meters, obstruction = pupil.Obstruction,
                edge_angle = (float)pupil.EdgeAngle.Radians, edges = (uint)pupil.Edges, vanes = (uint)pupil.Vanes, vane_width = (float)pupil.VaneWidth.Meters,
                vane_angle = (float)pupil.VaneAngle.Radians, field = (float)pupil.Field.Radians, samples = (uint)pupil.Samples,
            }).Called(ShaderFunction.StarInstrumentSpread)),
            ProceduralField.InstrumentReach reach => new Work.Kernel(new KernelRecord(ShaderFunction.StarInstrumentReach), [reach.Instrument]),
            ProceduralField.FilmTable film => Films.Table(film, generated.Extent),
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
            ProceduralField.Peaks peaks => new Work.Kernel(
                KernelRecord.Of(new Peak_key { light = new Light_weights { rgb = peaks.Working.Luminance }, stops = peaks.Stops, within = peaks.Within }).Called(ShaderFunction.ImagingPeakKey),
                [peaks.Input, peaks.Finest, peaks.Fine, peaks.Coarse, peaks.Coarsest, peaks.Brightest]),
            ProceduralField.DepthMeters depth => new Work.Kernel(KernelRecord.Of(new shading_camera_depth { scale = depth.Meters }).Called(ShaderFunction.DepthMeters), [depth.Distances]),
            ProceduralField.UnitNormals normals => new Work.Kernel(new KernelRecord(ShaderFunction.UnitNormals), [normals.Sums]),
            ProceduralField.ReferencePicture { Lighting: var lighting } =>
                from table in Picture.Table([.. lighting.Highlights.Bind(static lamp => Seq(
                    new Vector4(lamp.Center, lamp.Sharpness, lamp.Intensity), new Vector4(lamp.Gel.Color, 0f))), Vector4.Zero])
                select (Work)new Work.Kernel(KernelRecord.Of(lighting.Parameters()).Called(ShaderFunction.ImagingReferencePicture), [table]),
            ProceduralField.Flare flare => Work.Draw((flare, generated.Extent), generated.Extent, Flares.Drawn),
            ProceduralField.Rays rays => Work.Draw((rays, generated.Extent), generated.Extent, Flares.Marched),
            ProceduralField.Normals normals => new Work.Kernel(NormalDispatch(normals)),
            ProceduralField.Tiled tiled => new Work.Kernel(KernelRecord.Of(bind => new metal_tiled_parameters {
                tile = bind(tiled.Tile), frame = tiled.Frame, has_seed = tiled.Seed.IsSome.Flag,
                seed = tiled.Seed.Map(static seed => seed.Parameters()).IfNone(new metal_seed_parameters()),
            })),
            ProceduralField.NoiseMask mask => Work.Draw((Mask: mask, generated.Extent), generated.Extent, static (scope, held, destination) =>
                scope.Record(nameof(Planners.imaging_noise_mask_plan), _ => new imaging_noise_mask {
                    domain = held.Mask.Domain, frames = (uint)held.Mask.Frames, seed = held.Mask.Seed, spread = held.Mask.Deviation, persistence = held.Mask.Persistence,
                }, held.Extent, ((uint)imaging_noise_mask_role.mask, destination), [])),
            ProceduralField.Patches patches => Selections.Patched(patches, generated.Extent),
            ProceduralField.Distance distance => Interpreted(distance.Field, distance.Frame, static header => KernelRecord.Of(header).Called(ShaderFunction.Distance)),
            ProceduralField.ScatterCoverage scattered => new Work.Kernel(KernelRecord.Of(bind => new metal_scatter_coverage_parameters {
                scatter = Scattering(scattered.Elements, plane => bind(plane)), softness = scattered.Softness,
            })),
            ProceduralField.Focus focus => Interpreted(focus.Region, focus.Frame, header =>
                KernelRecord.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap })),
            ProceduralField.Spread spread => Work.Draw((spread.Function, generated.Extent), generated.Extent, Lenses.Spread),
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
            ProceduralField.Bolt bolt => Bolts.Encode(bolt, generated.Extent),
            ProceduralField.DamagedSignal signal => new Work.Kernel(
                KernelRecord.Of(bind => signal.Parameters(Scattering(signal.Blocks, plane => bind(plane)))).Called(ShaderFunction.ImagingGlitch), [signal.Codes, .. signal.Motion.Map(static motion => motion.Vectors).ToSeq()]),
            PlayedVideo video => Videos.Played(video, generated.Extent),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    internal static KernelRecord NormalDispatch(ProceduralField.Normals normals)
        => KernelRecord.Of(new metal_normals_parameters {
            seed = normals.Seed.Parameters(),
            has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0),
        });

    private static Work.Kernel Striped(ProceduralField.Stripes stripes) {
        (double sine, double cosine) = double.SinCos(stripes.Bend.Radians);
        return Dispatch(
            new Stripe_layer {
                frame = stripes.Frame, bend = new Vector2((float)cosine, (float)sine), wavelength = stripes.Wavelength, start = stripes.Start, radial = stripes.Radial,
            },
            Summed(stripes.Colors, stripes.Encoding, stripes.Profile, stripes.Duty));
    }

    private static Seq<KernelSource> Summed(RampTable ramp, ColorEncoding encoding, WaveProfile profile, float duty = 0.5f) {
        Picture bins = PixelKernel.Of(new Ramp_bins { profile = profile.Code, offset = ramp.Offset, duty = duty }).Drawn(s_rampBins, [ColorKernels.Table(ramp.Samples.AsSpan(), encoding.Transfer)]);
        Picture within = new Picture.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true));
        Picture totals = Kernel(ShaderFunction.RampTotals).Drawn(s_rampBlocks, bins, within);
        return [bins, within, totals, new Picture.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false))];
    }

    private static Fin<Work> Interpreted(DistanceField region, Matrix3x2 frame, Func<metal_field_program_parameters, KernelRecord> record, params Seq<KernelSource> reads)
        => DistanceProgram.Encode(region, frame, record).Map(Work (program) => new Work.Kernel(program, reads));
}
