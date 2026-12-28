using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Volumes;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("What each filter and each drawn field asks of the native library: one plan, its record and the pictures in its roles")]
internal static class PictureOperations {
    // --- [WORK]

    internal static Fin<Work> Plan(Picture.Filtered pass)
        => pass.Filter switch {
            ImageFilter.Crop crop => Work.Transform(pass.Input, crop, static (scope, held, source, destination) => scope.Copy(destination, [(source, held.Region, Point.Empty)]),
                static (held, source) => Fault.Unless(new Rectangle(0, 0, source.Width, source.Height).Contains(held.Region), ImagingReason.Range, (held.Region, source))
                    .Bind(_ => PixelExtent.Validated(held.Region.Width, held.Region.Height))),
            TracedWarp traced => WarpMaps.Traced(pass.Input, traced.Warp),
            SeparatedColors colors => Work.Transform(pass.Input, colors, static (scope, held, source, destination) =>
                (from size in IO.lift(source.Dimensions)
                 from radii in held.Blur.Traverse(lens => scope.Record(Lenses.Stated(lens, None, size), size)).As()
                 let radius = radii.Bind(static made => made.Find((uint)imaging_defocus_role.radius)).Bind(static plane => plane.As<IMTLTexture>())
                 from shown in scope.Record(Lenses.Stated(held, source, radius), size, destination)
                 select unit).Bracket()),
            LocalToneFilter { Whole.IsSome: true, SurveysWholePicture: true } tone => LocalContrast.Parted(pass.Input, tone),
            ReliefMap { Measure.Halved: not 0 } relief => Reliefs.Leveled(pass.Input, relief),
            ImageFilter.Gaussian or SmearFilter or ImageFilter.Correlation or EdgeResponse or ImageFilter.Scale or ImageFilter.Transpose or ImageFilter.CumulativeSum or ImageFilter.NormalScores
                or FilmFilter or FilmBurnFilter or FilmWearFilter or CaptureFilter or BrightPass or DefocusFilter or GlareFilter or Brushwork or GlassFilter or LocalToneFilter
                or ImageFilter.Extremum or ImageFilter.Dilate or NoiseReduction or DefectSearch or RepairFilter or DeblurFilter or ForegroundFilter or CannyEdges or CoherentLines
                or NetworkGrade or ImageFilter.Guided or KuwaharaFilter or HatchFilter or StippleFilter or PaintFilter or ReliefMap or ReliefPadding or Outlines or AdaptiveSharpen
                or EdgeMatte or FringeRemoval or FlickerRemoval or ImageFilter.Residual
                => Work.Operation((pass.Input.Content, Pass: pass), pass.Input, static (held, size, textures) => Stated(held.Pass.Filter, held.Pass.Input, size, textures),
                    stable: pass.Filter is not (HatchFilter { Lead.Motion.IsSome: true } or StippleFilter { Lead.Motion.IsSome: true } or PaintFilter { Lead.Motion.IsSome: true })),
        };

    [Description("Work of a picture a plan generates. What its settings refuse by themselves is refused here, before anything is recorded")]
    internal static Fin<Work> Plan(PictureGenerator generator, PixelExtent extent)
        => Stated(generator, extent, Unread).Map(static _ => unit).BindFail(static Fin<Unit> (error) => error.HasReason(ImagingReason.Unsupported) ? unit : error)
            .Map(_ => Work.Operation(generator, extent, Stated));

    [Description("How far a step over a picture of a size reads around a pixel, refused where the whole picture decides")]
    internal static Fin<EffectReach> Reach(PictureStep step, PixelExtent whole)
        => step switch {
            Outlines outlines => Contours.Reach(outlines, whole),
            ImageFilter filter => Stated(filter, new Picture.Frame(), whole, Unread).Bind(operation => operation.Reach(whole, filter.GetType())),
            STMap map => WarpMaps.Reach(map, whole),
            Printing.Stage { Sheet: var sheet, Wanted: PrintStage.Proof } => Impressions.Reach(sheet, whole),
            PopulationLayer population => Populations.Reach(population, whole),
            PictureGenerator generator => Stated(generator, whole, Unread).Bind(operation => operation.Reach(whole, generator.GetType())),
            QuantizationScheme scheme => QuantizationKernels.Reach(scheme),
            SortOrder order => Sorted(order, new Picture.Frame()).Reach(whole, order.GetType()),
        };

    [Description("Stands for a texture where an operation is asked about ahead of its pictures")]
    private static Fin<IMTLTexture> Unread(Picture picture) => Fault.Of(ImagingReason.Unsupported, picture.GetType());

    // --- [FILTERS]

    private static Fin<PlannedOperation> Stated(ImageFilter filter, Picture input, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures)
        => filter switch {
            ImageFilter.Gaussian gaussian => Blurred(gaussian, input),
            SmearFilter smeared => Blurred(smeared, input),
            ImageFilter.Correlation correlation => Correlated(input, [correlation], imaging_correlation_joining.sum),
            EdgeResponse { Operator: var edge } => Correlated(input, edge.Kernels, edge.Strongest ? imaging_correlation_joining.strongest : imaging_correlation_joining.norm, edge.Gain),
            ImageFilter.Scale scale => Resized(input, size, scale.Extent, new imaging_resizing {
                region = scale.Region.Map(Statistics.Region).IfNone(default(shading_sample_region)), origin = scale.Window.Corner, whole = scale.Window.Size,
                shrinking = scale.Shrinking.Parameters(), growing = scale.Growing.Parameters(), across = scale.Border.Across, down = scale.Border.Down,
                pixels = new shading_color_pixel { encoding = input.Content.Encoding.Map(static held => held.Stored).IfNone(default(shading_color_encoding)), alpha = input.Content.Code() },
                numbers = (scale.Apart || input.Content is PixelContent.Values).Flag,
            }),
            ImageFilter.Transpose => Resized(input, size, size.Transposed, new imaging_resizing {
                shrinking = Resampling.Nearest.Parameters(), growing = Resampling.Nearest.Parameters(), across = WrapMode.Clamp, down = WrapMode.Clamp, numbers = 1u,
                orientation = imaging_orientation.left_mirrored,
            }),
            ImageFilter.CumulativeSum sum => Fault.Unless(sum.Axis is 0 or 1, ImagingReason.Range, sum.Axis)
                .Map(_ => Statistics.Lanes(input, imaging_measurement_role.sums, new imaging_running_sum { upright = (uint)sum.Axis, exclusive = sum.Exclusive.Flag })),
            ImageFilter.NormalScores => Statistics.Lanes(input, imaging_measurement_role.scores),
            FilmFilter film => Films.Stated(film, input),
            FilmBurnFilter film => Films.Stated(film, input),
            FilmWearFilter worn => Films.Stated(worn, input),
            CaptureFilter captured => Sensors.Stated(captured, input),
            BrightPass bright => Lenses.Stated(bright, input),
            DefocusFilter lens => Lenses.Stated(lens, Some(input), size),
            SeparatedColors colors => Lenses.Stated(colors, input, colors.Blur.Bind(static lens => lens.Depth)),
            GlareFilter glare => Lenses.Stated(glare, input),
            Brushwork brushwork => WarpMaps.Brushed(brushwork, size),
            GlassFilter glazed => Panes.Stated(glazed, input, size),
            LocalToneFilter tone => LocalContrast.Stated(tone, input, [imaging_local_tone_role.picture]),
            ImageFilter.Extremum extremum => PlannedOperation.Of(nameof(Planners.imaging_extremum_plan), new imaging_extremum {
                radius = (float)extremum.Radius,
                shape = extremum.Shape.Map(row: imaging_extremum_shape.row, column: imaging_extremum_shape.column, square: imaging_extremum_shape.square, octagon: imaging_extremum_shape.octagon),
            }, imaging_extremum_role.extreme, [(imaging_extremum_role.picture, input)]),
            ImageFilter.Dilate dilate => Picture.Table([.. dilate.Probe.Select(Vector4.CreateScalar)], dilate.Width).Map(heights => PlannedOperation.Of(nameof(Planners.imaging_extremum_plan),
                new imaging_extremum { radius = 1f, shape = imaging_extremum_shape.table, columns = (uint)dilate.Width, rows = (uint)dilate.Height }, imaging_extremum_role.extreme,
                [(imaging_extremum_role.picture, input), (imaging_extremum_role.table, heights)])),
            NoiseReduction noise => Restoration.Stated(noise, input, size),
            DefectSearch defects => Restoration.Stated(defects, input, size),
            RepairFilter repair => Restoration.Stated(repair, input, size),
            DeblurFilter blurred => Restoration.Stated(blurred, input, size, textures),
            ForegroundFilter parts => Selections.Stated(parts, input),
            CannyEdges canny => PlannedOperation.Of(nameof(Planners.imaging_edge_trace_plan), new imaging_edge_trace {
                source = new imaging_edge_source {
                    measure = canny.Perceptual ? PixelMeasure.PerceivedLightness : PixelMeasure.Light, light = new imaging_light_weights { rgb = new Vector3(1f / 3f) },
                },
                deviation = float.Max(0.5f, canny.Sigma.IfNone(1.6f)), low = canny.Low, high = canny.High, rounds = (uint)canny.HysteresisPasses.IfNone(1),
            }, imaging_edge_trace_role.edges, [(imaging_edge_trace_role.scene, input)]),
            CoherentLines lines => PlannedOperation.Of(nameof(Planners.imaging_coherent_lines_plan), new imaging_coherent_lines {
                ink = lines.Ink, paper = lines.Paper, light = lines.Working.Weights, width = lines.Width, threshold = lines.Threshold, softness = lines.Softness,
                coherence = lines.Coherence, fill = lines.Fill, structure = new imaging_structure { deviation = (float)lines.Smoothing, faint = MediaTypes.imaging_structure_faint },
            }, imaging_coherent_lines_role.drawing, [(imaging_coherent_lines_role.picture, input), (imaging_coherent_lines_role.form, lines.Form)]),
            NetworkGrade grade => ImageNetworks.Stated(grade, input),
            ImageFilter.Guided guided => PlannedOperation.Of(nameof(Planners.imaging_guided_filter_plan), new imaging_guided_filter {
                guide = new imaging_guide_measure { light = guided.Working.Weights, color = guided.Color, black = guided.Black },
                tolerance = guided.Tolerance, radius = (uint)guided.Radius, reduction = (uint)guided.Downsample.IfNone(0), scalar = guided.Scalar.Flag,
            }, imaging_guided_role.smoothed, [(imaging_guided_role.picture, input), (imaging_guided_role.guide, guided.Guide), (imaging_guided_role.weights, guided.Weights)]),
            KuwaharaFilter flattened => Painting.Stated(flattened, input, textures),
            HatchFilter hatched => Painting.Stated(hatched, input, size),
            StippleFilter stippled => Painting.Stated(stippled, input),
            PaintFilter painted => Painting.Stated(painted, input, size, textures),
            ReliefMap relief => Reliefs.Stated(relief, input),
            ReliefPadding padded => Reliefs.Stated(padded, input),
            Outlines outlines => Contours.Stated(outlines, input, size, textures),
            AdaptiveSharpen sharpen => PlannedOperation.Of(nameof(Planners.imaging_sharpening_plan), sharpen.Parameters(sharpen.Working.Weights), imaging_sharpening_role.sharp,
                [(imaging_sharpening_role.picture, input)]),
            EdgeMatte { Matte: var matte } edge => PlannedOperation.Of(nameof(Planners.imaging_edge_matte_plan), new imaging_edge_matte {
                matte = new imaging_threshold_matte {
                    foreground = matte.Foreground, background = matte.Background, threshold = matte.Threshold, softness = matte.Softness, luminance = matte.Working.Luminance,
                },
                reach = edge.Reach,
            }, imaging_edge_matte_role.matte, [(imaging_edge_matte_role.picture, input)]),
            FringeRemoval fringes => PlannedOperation.Of(nameof(Planners.imaging_fringe_removal_plan), fringes.Parameters(fringes.Working.Weights), imaging_restoration_role.restored,
                [(imaging_restoration_role.picture, input)]),
            FlickerRemoval flicker => PlannedOperation.Of(nameof(Planners.imaging_flicker_plan), new imaging_flicker_removal { amount = flicker.Amount, limit = flicker.Limit },
                imaging_flicker_role.restored, [(imaging_flicker_role.picture, input), (imaging_flicker_role.levels, flicker.Levels), (imaging_flicker_role.steady, flicker.Steady)]),
            ImageFilter.Residual residual => PlannedOperation.Of(nameof(Planners.imaging_detail_plan), new imaging_detail { denoised = (residual.Estimate is Picture.Denoised).Flag },
                imaging_detail_role.restored, [(imaging_detail_role.picture, input), (imaging_detail_role.reference, residual.Reference), (imaging_detail_role.estimate, residual.Estimate)]),
            ImageFilter.Crop or TracedWarp => Fault.Of(ImagingReason.Unsupported, filter.GetType()),
        };

    // --- [BLUR]

    private static PlannedOperation Blurred(ImageFilter.Gaussian gaussian, Picture input) {
        const float Softness = 0.25f;
        return PlannedOperation.Of(nameof(Planners.imaging_blur_plan), new imaging_blur_work {
            blur = new imaging_blur {
                radius = new Vector2((float)gaussian.SigmaX, (float)gaussian.SigmaY) / Softness, opening = imaging_blur_opening.even, softness = Softness, edge = Edge(gaussian.Border),
            },
            frame = new imaging_blur_frame { pixel = 1f, reads = 256u, exact = 1 },
        }, imaging_blur_role.picture, [(imaging_blur_role.scene, input)]);
    }

    private static PlannedOperation Blurred(SmearFilter smeared, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_path_blur_plan), new imaging_path_blur_work {
            blur = new imaging_path_blur {
                travel = smeared.Travel, center = smeared.Center, zoom = smeared.Zoom, spin = smeared.Spin, order = smeared.Order, roundness = smeared.Roundness, shutter = smeared.Shutter.Parameters(),
                reach = smeared.Reach, softness = smeared.Softness, dispersion = smeared.Dispersion, steadiness = smeared.Steadiness,
                edge = smeared.Border.Map(Edge).IfNone(imaging_blur_edge.normalize),
            },
            motion = smeared.Motion.Map(static held => held.Field).IfNone(default(shading_motion_field)),
            frame = new imaging_blur_frame { pixel = 1f, reads = 256u, primaries = ColorEncoding.Linear(smeared.Working).Stored.primaries },
        }, imaging_blur_role.picture, [
            (imaging_blur_role.scene, input), (imaging_blur_role.share, smeared.Share), (imaging_blur_role.motion, smeared.Motion.Map(static held => held.Vectors)),
        ]);

    private static imaging_blur_edge Edge(WrapMode border)
        => border switch {
            WrapMode.TransparentBlack => imaging_blur_edge.transparent,
            WrapMode.Clamp => imaging_blur_edge.clamp,
            WrapMode.Periodic => imaging_blur_edge.periodic,
            WrapMode.Mirror => imaging_blur_edge.mirror,
        };

    // --- [CONVOLUTION]

    internal static unsafe PlannedOperation Correlated(PlannedSource input, Seq<ImageFilter.Correlation> kernels, imaging_correlation_joining joining, float gain = 1f) {
        float[] weights = [.. kernels.SelectMany(static kernel => kernel.Weights)];
        WrapMode beyond = kernels.Head.Map(static kernel => kernel.Border).IfNone(WrapMode.Clamp);
        return PlannedOperation.Of(nameof(Planners.imaging_correlation_plan), pins => new imaging_correlation {
            filters = pins.Of<imaging_correlation_filter>(kernels.Map(static kernel => new imaging_correlation_filter {
                width = (uint)kernel.Width, height = (uint)kernel.Height, left = -(kernel.Width / 2), top = -(kernel.Height / 2),
            }).ToArray()), filter_count = (nuint)kernels.Count,
            weights = pins.Of<float>(weights), weight_count = (nuint)weights.Length, joining = joining, gain = gain, across = beyond, down = beyond,
        }, imaging_correlation_role.answer, [(imaging_correlation_role.picture, input)]);
    }

    internal static Work Plan(Picture.Convolved pass)
        => Work.Operation(pass, pass.Input, static (held, _, textures) => textures(held.Spread).Map(taps => PlannedOperation.Of(nameof(Planners.imaging_convolution_plan), new imaging_convolution {
            width = (uint)taps.Width, height = (uint)taps.Height, across = held.Border, down = held.Border, share = 1f, lanes = imaging_convolution_lanes.all,
        }, imaging_convolution_role.picture, [(imaging_convolution_role.scene, held.Input), (imaging_convolution_role.spread, held.Spread)])));

    // --- [RESIZING]

    [Description("Numbers a pass holds, at another size")]
    internal static IO<MPSImage> Resized(CommandScope scope, MPSImage source, PixelExtent extent)
        => IO.lift(source.Dimensions).Bind(size => size == extent ? IO.pure(source)
            : from held in scope.Scratch(extent, (int)source.FeatureChannels)
              from resized in scope.Record(Resized(source, size, extent, new imaging_resizing {
                  shrinking = Resampling.Linear.Parameters(), growing = Resampling.Linear.Parameters(), across = WrapMode.Clamp, down = WrapMode.Clamp, numbers = 1u,
              }), extent, held)
              select (MPSImage)held);

    private static PlannedOperation Resized(PlannedSource input, PixelExtent size, PixelExtent extent, imaging_resizing stated)
        => PlannedOperation.Of(nameof(Planners.imaging_resizing_plan), stated with { columns = (uint)size.Width, rows = (uint)size.Height }, imaging_resizing_role.resized,
            [(imaging_resizing_role.picture, input)]) with { Size = extent, Resizes = true };

    // --- [ORDER]

    internal static Work Plan(Picture.Sorted pass)
        => Work.Operation(pass, pass.Input, static (held, _, _) => Sorted(held.Order, held.Input), stable: !Remembers(pass.Order));

    private static PlannedOperation Sorted(SortOrder order, Picture input)
        => order switch {
            SortOrder.Keyed keyed => PlannedOperation.Of(nameof(Planners.imaging_row_sort_plan), new imaging_row_sort { channel = keyed.Descending ? -1 - keyed.Channel : 1 + keyed.Channel },
                imaging_row_sort_role.sorted, [(imaging_row_sort_role.table, input)]),
            SortOrder.Spans spans => Spanned(spans, input),
        };

    private static bool Remembers(SortOrder order) => order is SortOrder.Spans and ({ Margin: > 0f } or { Hold.IsSome: true });

    private static unsafe PlannedOperation Spanned(SortOrder.Spans spans, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_sort_plan), pins => new imaging_sort {
            spans = new imaging_spans {
                measure = spans.Measure, stops = spans.Stops.Flag, encoding = spans.Encoding.Stored, light = spans.Encoding.Gamut.Weights,
                low = spans.Low, high = spans.High, margin = spans.Margin, descending = spans.Descending.Flag, jitter = spans.Jitter, length = (uint)spans.Length,
                raggedness = spans.Raggedness, angle = (float)spans.Heading.Radians, share = spans.Share, seed = spans.Seed.Parameters(),
            },
            motion = pins.Of(spans.Motion.Map(static motion => motion.Field)),
            hold = spans.Hold.Map(static hold => (float)hold.Time.TotalSeconds).IfNone(0f), interval = spans.Hold.Map(static hold => (float)hold.Interval.TotalSeconds).IfNone(0f), origin = spans.Origin.Parameters(),
        }, spans.Moves ? imaging_sort_role.moves : imaging_sort_role.picture, [
            (imaging_sort_role.scene, input), (imaging_sort_role.mask, spans.Within), (imaging_sort_role.share, spans.Weight),
            (imaging_sort_role.motion, spans.Motion.Map(static motion => motion.Vectors)),
        ]).Following(Remembers(spans));

    // --- [GENERATORS]

    [Description("A generated picture whose settings state all there is to its operation. What has to be lowered or asked first stands in the graph")]
    internal static Fin<PlannedOperation> Stated(PictureGenerator generator, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures)
        => generator switch {
            MotionBlur blur => Reprojections.Stated(blur),
            DifferenceMap difference => Reprojections.Stated(difference),
            OpticalFlow flow => Reprojections.Stated(flow),
            JoinedMotion joined => Reprojections.Stated(joined),
            PictureBetween between => Reprojections.Stated(between),
            Antialiasing edges => PlannedOperation.Of(nameof(Planners.imaging_antialiasing_plan), new imaging_antialias {
                light = new imaging_light_weights { rgb = edges.Luminance }, threshold = edges.Threshold, search = (uint)edges.Search, encoded = edges.Encoded.Flag,
            }, imaging_antialiasing_role.smooth, [(imaging_antialiasing_role.picture, edges.Picture), (imaging_antialiasing_role.kept, edges.Protection)]),
            Debanding deband => PlannedOperation.Of(nameof(Planners.imaging_debanding_plan), new imaging_debanding {
                deband = new() { radius = deband.Radius, threshold = deband.Threshold, dither = deband.Dither, step = deband.Stored },
                output = deband.Curve.Parameters(deband.Working), origin = deband.Origin.Parameters(),
            }, imaging_restoration_role.restored, [(imaging_restoration_role.picture, deband.Picture)]),
            GainMapEncoding encode => Restoration.Stated(encode),
            GainMapDecoding decode => Restoration.Stated(decode),
            SurfacePicture drawn => Surfaces.Stated(drawn, textures),
            DepthVeil veil => LocalContrast.Stated(veil),
            FilmTable table => PlannedOperation.Of(nameof(Planners.imaging_film_table_plan), table.Process.Parameters(table.Working), imaging_film_role.table),
            FlareLayer flare => Flares.Stated(flare),
            PointSpreadPicture spread => Lenses.Stated(spread),
            WeatherView weather => Storms.Stated(weather),
            StreamFrame frame => Streams.Stated(frame, size, textures),
            GroundWeatherView ground => Grounds.Stated(ground),
            SeaView sea => Waters.Stated(sea),
            LightNetPicture net => PlannedOperation.Of(nameof(Planners.effect_light_net_plan), new effect_light_net_scene {
                net = net.Settings.Parameters(working: Gamut.StandardRgb), seconds = net.Time,
                margin = net.Window.Map(held => -new Vector4(
                    held.Origin.X, held.Origin.Y, held.Extent.Width - held.Origin.X - size.Width, held.Extent.Height - held.Origin.Y - size.Height)).IfNone(Vector4.Zero),
            }, effect_light_net_role.picture, [(effect_light_net_role.scene, net.Scene)]),
            VolumePicture volumes => LitVolumes.Stated(volumes),
            PaintedFlame flame => LitVolumes.Stated(flame),
            ScatterSites sites => Populations.Stated(sites),
            LightningBolt bolt => Bolts.Stated(bolt),
            IndirectLightPicture light => PlannedOperation.Of(nameof(Planners.effect_indirect_light_plan),
                light.Settings.Parameters(working: Gamut.StandardRgb, given_source: default, destination: default), effect_indirect_light_role.picture,
                [(effect_indirect_light_role.scene, light.Scene), (effect_indirect_light_role.sources, light.Sources), (effect_indirect_light_role.walls, light.Walls),
                    (effect_indirect_light_role.normals, light.Normals)]),
            SkyView sky => Atmospheres.Stated(sky),
            Sunlight sunlight => Atmospheres.Stated(sunlight),
            FogLayer fog => Atmospheres.Stated(fog),
            SkyKeyProfile sky => Found(imaging_sky_role.profile, new imaging_sky { band = sky.Band }, sky.Input, [(imaging_sky_role.matte, sky.Matte)], textures),
            SkyKey sky => Found(imaging_sky_role.sky, new imaging_sky { band = 1f, retention = sky.ReachRetention }, sky.Input, [
                (imaging_sky_role.matte, sky.Matte), (imaging_sky_role.profile, Some(sky.Profile)),
            ], textures),
            PeakKey peaks => PlannedOperation.Of(nameof(Planners.imaging_peak_key_plan), new imaging_peak_key {
                light = peaks.Working.Weights, size = peaks.Size, stops = peaks.Stops, within = peaks.Within,
            }, imaging_peak_key_role.matte, [(imaging_peak_key_role.picture, peaks.Input)]),
            NoiseMask mask => PlannedOperation.Of(nameof(Planners.imaging_noise_mask_plan), new imaging_noise_mask {
                domain = mask.Domain, frames = (uint)mask.Frames, seed = mask.Seed, spread = mask.Deviation, persistence = mask.Persistence,
            }, imaging_noise_mask_role.mask),
            DrawnIsolines or Matching or Printing or Tiling or VectorView or DepthMeters or UnitNormals
                or TableSlice or StarfieldLayer or PopulationLayer or SplatPicture or ReferencePicture
                or DensityLayer or ColorFieldLayer or DamagedSignal or STMap or CameraVelocity or SurfacePlane => Fault.Of(ImagingReason.Unsupported, generator.GetType()),
        };

    private static Fin<PlannedOperation> Found(
        imaging_sky_role written, imaging_sky asked, Picture input, Seq<(imaging_sky_role Role, PlannedSource Source)> beside, Func<Picture, Fin<IMTLTexture>> textures)
        => textures(input).Bind(static scene => scene.Dimensions)
            .Map(size => PlannedOperation.Of(nameof(Planners.imaging_sky_plan), asked, written, [(imaging_sky_role.picture, input), .. beside]) with { Size = size });
}

internal static class LocalContrast {
    [Description("The tone of a part of a picture, by the curves of the tiles and the light of the air found once in a copy of the whole")]
    internal static Fin<Work> Parted(Picture input, LocalToneFilter filter)
        => filter.Whole.ToFin(Fault.Of(ImagingReason.Missing, nameof(filter.Whole))).Map(whole => {
            Seq<imaging_local_tone_role> roles = [.. filter.Equalization.IsSome ? Seq(imaging_local_tone_role.curves) : [], .. filter.Haze.Exists(static haze => haze.Air.IsNone) ? Seq(imaging_local_tone_role.air) : []];
            KernelRun run = Stated(filter with { Whole = None }, whole.Overview, roles).Run(whole.Size, None, roles.Map(static KernelOutput (_) => new KernelOutput.Picture()));
            Seq<(imaging_local_tone_role Role, Picture Table)> tables = roles.Map((role, index) => (role, run.Values(index))).Strict();
            return Work.Operation((Filter: filter, Input: input, Tables: tables), input, static (held, _, _) => Stated(held.Filter, held.Input, [imaging_local_tone_role.picture], held.Tables));
        });

    [Description("Share of the light that comes from the air before each surface, by the distance to it")]
    internal static PlannedOperation Stated(DepthVeil veil)
        => PlannedOperation.Of(nameof(Planners.imaging_local_tone_plan), pins => Settings(new LocalToneFilter([], Gamut.StandardRgb), pins) with { density = veil.Density }, imaging_local_tone_role.veil,
            [(imaging_local_tone_role.depth, veil.Distances)]);

    internal static PlannedOperation Stated(LocalToneFilter filter, Picture input, Seq<imaging_local_tone_role> written, Seq<(imaging_local_tone_role Role, Picture Table)> tables = default)
        => PlannedOperation.Of(nameof(Planners.imaging_local_tone_plan), pins => Settings(filter, pins), written, [
            (imaging_local_tone_role.scene, input), (imaging_local_tone_role.veil, filter.Haze.Bind(static removal => removal.Veil)), .. tables.Map(static row => (row.Role, new PlannedSource(row.Table))),
        ]).Asking(prepared: filter.SurveysWholePicture ? Seq(imaging_local_tone_role.curves, imaging_local_tone_role.air) : []);

    private static unsafe imaging_tone_by_area Settings(LocalToneFilter filter, PinnedMemory pins)
        => new() {
            tone = new imaging_local_tone {
                light = filter.Working.Weights, pivot = float.Log2(filter.Pivot), contrast = filter.Contrast, lift = filter.Lift, reach = filter.Reach,
                detail = filter.Detail, edge = filter.Edge, noise = filter.Noise, darkest = filter.Range.Low, brightest = filter.Range.High,
                equalization = filter.Equalization.Map(static tiles => tiles.Parameters(tiles.Range.Low, tiles.Range.High - tiles.Range.Low)).IfNone(default(imaging_tone_equalization)),
                haze = filter.Haze.Map(static removal => removal.Parameters(removal.Air.IfNone(Vector3.One))).IfNone(default(imaging_haze)),
            },
            gains = pins.Of<imaging_detail_gain>(filter.Gains.Map(static band => new imaging_detail_gain { width = band.Width, gain = band.Gain }).ToArray()), gain_count = (nuint)filter.Gains.Count,
            area = filter.Area, veil = filter.Haze.Bind(static removal => removal.VeilWidth).IfNone(filter.Haze.Exists(static removal => removal.Veil.IsSome) ? 0f : 1f / 64f),
            measures_air = filter.Haze.Exists(static removal => removal.Air.IsNone).Flag,
            origin = filter.Whole.Map(static whole => (whole.Extent, whole.Origin)).Corner, whole = filter.Whole.Map(static whole => (whole.Extent, whole.Origin)).Size,
        };
}
