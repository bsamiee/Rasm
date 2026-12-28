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
            ProceduralField.GroundWeather ground => Grounds.Encode(ground, generated.Extent),
            ProceduralField.Slice slice => Atmospheres.Encode(slice, generated.Extent),
            Shading shade => Surfaces.Encode(shade, generated.Extent),
            Matching match => ColorMatching.Encode(match, generated.Extent),
            Printing print => Impressions.Encode(print, generated.Extent),
            Tiling tiles => Tilings.Encode(tiles, generated.Extent),
            DrawnVectors drawn => VectorPicture.Lowered(drawn),
            ProceduralField.Starfield stars => Starfields.Encode(stars, generated.Extent),
            ProceduralField.FilmTable film => Films.Table(film, generated.Extent),
            ProceduralField.ScatterSites sites => Work.Draw((sites, generated.Extent), generated.Extent, Populations.Relaxed),
            ProceduralField.PopulationLayer population => Populations.Encode(population, generated.Extent),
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
            ProceduralField.Focus focus => Interpreted(focus.Region, focus.Frame, header =>
                KernelRecord.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap })),
            ProceduralField.Spread spread => Work.Draw((spread.Function, generated.Extent), generated.Extent, Lenses.Spread),
            ProceduralField.Noise noise => noise.Source.Parameters(noise.Time, noise.FourthCoordinate).Map<Work>(source => new Work.Kernel(
                KernelRecord.Of(new metal_noise_parameters {
                    source = source, frame = noise.Frame, seed = noise.Seed.Parameters(), fourth_coordinate = noise.FourthCoordinate,
                }))),
            ProceduralField.STMap => Fault.Of(ImagingReason.Unsupported, nameof(ProceduralField.STMap)),
            ProceduralField.DensityLayer layer => Formed(layer, generated.Extent),
            ProceduralField.Flame { Shape: var shape } flame => Dispatch(
                bind => new Flame {
                    glow = bind(ColorKernels.Table(flame.Glow.Samples.AsSpan(), flame.Encoding.Transfer)), frame = flame.Frame, seed = flame.Seed.Parameters(),
                    width = shape.Width, height = shape.Height, root = (float)shape.Root, lean = flame.Lean, climb = flame.Climb, churn = flame.Churn,
                    fold = shape.Fold, stretch = shape.Stretch, octaves = shape.Folds.Parameters(), turbulence = shape.Turbulence, sway = shape.Sway,
                    sheet = (float)shape.Sheet, soot = shape.Soot, cooling = (float)shape.Cooling, slices = (uint)shape.Slices,
                },
                []),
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
            ProceduralField.Grid layer => Ruled(layer, generated.Extent),
            ProceduralField.ShapeLayer shape => Dispatch(shape.Style.Parameters(shape.Frame, shape.Seed, shape.Band),
                [shape.Distances, ColorKernels.Table(shape.Encoding, shape.Style.Outline.Cons(shape.Style.Fill.ToSeq()))]),
            ProceduralField.Bolt bolt => Bolts.Encode(bolt, generated.Extent),
            ProceduralField.DamagedSignal signal => Videos.Damaged(signal, generated.Extent),
            PlayedVideo video => Videos.Played(video, generated.Extent),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    internal static KernelRecord NormalDispatch(ProceduralField.Normals normals)
        => KernelRecord.Of(new metal_normals_parameters {
            seed = normals.Seed.Parameters(),
            has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0),
        });

    private static Work Formed(ProceduralField.DensityLayer layer, PixelExtent extent) {
        VortexField vortex = layer.Vortex.IfNone(static () => VortexField.Default with { Radius = ShortSideLength.Create(0f) });
        imaging_density_picture picture = new() {
            paint = new imaging_density_transfer {
                extinction = new Vector3(layer.Extinction.IfNone(-1f)), absorbed = 1f, toward = new Vector3(layer.Lighting, 0f), shadow = layer.Shadow,
                lit = layer.Lit, risen = layer.Risen, level = layer.Level,
            },
            cover = 1f,
            matter = new imaging_noise_density {
                noise = layer.Source.At(layer.Time, layer.Seed), bend = layer.Bend.At(layer.Time, layer.Seed), bend_reach = layer.Warp,
                vortex_radius = vortex.Radius, vortex_twist = (float)vortex.Twist.Revolutions, vortex_tunnel = vortex.Tunnel, vortex_turns = vortex.Turns(layer.Time),
                vortex_arms = (uint)vortex.Arms,
                envelope = layer.Envelope.Map(static envelope => new Vector3(Vector2.One / new Vector2(envelope.Width, envelope.Height), 0f)).IfNone(Vector3.Zero),
                contrast = layer.Contrast, bank = layer.Bank,
            },
            frame = layer.Frame,
        };
        return Work.Draw((
            Picture: picture, Colors: ColorKernels.Table(layer.Colors.Samples.AsSpan(), layer.Encoding.Transfer),
            Glow: layer.Glow.Map(ramp => ColorKernels.Table(ramp.Samples.AsSpan(), layer.Encoding.Transfer))), extent, static (scope, held, shown) =>
                scope.Record(nameof(Planners.imaging_density_plan), _ => new imaging_density { picture = held.Picture }, (imaging_density_role.shown, shown),
                    [(imaging_density_role.colors, held.Colors), (imaging_density_role.glow, held.Glow)]));
    }

    private static unsafe Work Ruled(ProceduralField.Grid layer, PixelExtent extent) {
        Grid grid = layer.Settings;
        float cell = grid.Cell;
        imaging_courses laid = grid.Pattern.Map(
            lines: new imaging_courses(), checker: new imaging_courses { alternating = 1u }, brick: new imaging_courses(), dots: new imaging_courses { dotted = 1u },
            hexagon: new imaging_courses { cell = imaging_courses_cell.hexagon }, triangle: new imaging_courses { cell = imaging_courses_cell.triangle }) with {
            width = (float)grid.Aspect,
            offset = grid.Offset,
            offset_every = uint.CreateSaturating(grid.OffsetPeriod),
            squash = (float)grid.Squash,
            squash_every = uint.CreateSaturating(grid.SquashPeriod),
        };
        bool open = grid.Pattern == GridPattern.Lines || grid.Pattern == GridPattern.Dots;
        imaging_ornament_picture picture = new() {
            frame = layer.Frame * Matrix3x2.CreateScale(1f / cell),
            strap = new shading_ornament_strap { width = (1u + laid.dotted) * grid.LineWidth.Share / cell, crown = 1f, seed = layer.Seed.Hashed },
            kinds = laid.alternating, spread = open || laid.alternating is 1u ? 0f : (float)grid.ColorSpread, edge = layer.Band / cell,
        };
        Seq<Vector4> inks = Seq(grid.LineColor, grid.CellColor, grid.AlternateColor).Map(layer.Encoding.Gamut.Linear);
        return Work.Draw((Picture: picture, Laid: laid, Colors: ColorKernels.Table((open ? [inks[0], Vector4.Zero, Vector4.Zero] : inks).AsSpan(), layer.Encoding.Transfer)), extent,
            static (scope, held, shown) => scope.Record(nameof(Planners.imaging_ornament_plan),
                pins => new imaging_ornament { picture = held.Picture, courses = pins.Of<imaging_courses>(new[] { held.Laid }) }, (imaging_ornament_role.shown, shown),
                [(imaging_ornament_role.colors, held.Colors)]));
    }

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
