using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Target(CommandScope Scope, MPSImage Source, MPSImage Destination, PixelExtent Extent) {
    internal IO<MPSTemporaryImage> Scratch => Scope.Scratch(Extent);

    internal IO<Unit> Dispatch(KernelRecord record, Seq<Option<MPSImage>> reads) => Scope.Dispatch(record, Destination, reads);

    internal IO<MPSImage> Read(Picture pass)
        => from image in Scope.Image(pass)
           from matched in IO.lift(Fault.Unless((image.Width, image.Height) == ((nuint)Extent.Width, (nuint)Extent.Height),
               MetalReason.Mismatch, (image.Width, image.Height, Extent)))
           select image;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filtering {
    // --- [PLANNING]

    internal static Work Plan(Picture.Filtered pass) {
        (Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>> extent) = Program(pass);
        return Work.Transform(pass.Input, (pass.Input.Content, pass.Filter), (scope, _, source, destination) => source.Colored.Bind(extent => encode(new Target(scope, source, destination, extent))),
            (_, source) => extent(source), stable: pass.Filter is not (ImageFilter.Hatched { Lead.Motion.IsSome: true } or ImageFilter.Stippled { Lead.Motion.IsSome: true } or ImageFilter.Painted { Lead.Motion.IsSome: true }));
    }

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent) Program(Picture.Filtered pass)
        => pass.Filter switch {
            ImageFilter.Gaussian gaussian => Pass(target => Blur(target, gaussian)),
            ImageFilter.Correlation correlation => Pass(target => Correlate(target, [correlation], imaging_correlation_joining.sum)),
            ImageFilter.AdaptiveSharpen sharpen => Pass(target =>
                IO.lift(Fault.Unless(
                    sharpen.Amount is >= 0f and < float.PositiveInfinity && sharpen.Radius is >= 0f and < float.PositiveInfinity
                    && sharpen.Onset >= 0f && sharpen.Ceiling >= sharpen.Onset && float.IsFinite(sharpen.Ceiling), ImagingReason.Range, sharpen))
                .Bind(_ => target.Dispatch(KernelRecord.Of(sharpen.Parameters(new Light_weights { rgb = sharpen.Working.Luminance })).Called(ShaderFunction.ImagingSharpen), [target.Source]))),
            ImageFilter.Dilate dilate => Pass(target =>
                (from probe in IO.lift(Odd(dilate))
                 from kernel in use(() => new MPSImageDilate(target.Scope.Renderer.Device, (nuint)probe.Width, (nuint)probe.Height, probe.Values))
                 from dilated in target.Scope.Encode(kernel, target.Source, target.Destination, (UInt128)((ulong)probe.Width << 32 | (uint)probe.Height))
                 select dilated).Bracket()),
            ImageFilter.Crop { Region: var region } => Pass(target => target.Scope.Copy(target.Destination, [(target.Source, region, Point.Empty)]),
                source => from extent in PixelExtent.Validated(region.Width, region.Height)
                          from fit in Fault.Unless(region.Left >= 0 && region.Top >= 0 && region.Left <= source.Width - region.Width
                              && region.Top <= source.Height - region.Height, ImagingReason.Range, (region, source))
                          select extent),
            ImageFilter.Scale scale => Pass(target => Resize(target, scale, pass.Input.Content), _ => scale.Extent),
            ImageFilter.Transpose => Pass(static target => target.Scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageTranspose(device), target.Source, target.Destination),
                static source => source.Transposed),
            ImageFilter.CumulativeSum sum => Pass(target => IO.lift(Fault.Unless(sum.Axis is 0 or 1, ImagingReason.Range, sum.Axis)).Bind(_ =>
                Answered(target, imaging_measurement_role.sums, new imaging_running_sum { upright = (uint)sum.Axis, exclusive = sum.Exclusive.Flag }))),
            ImageFilter.Photographed film => Pass(target => Films.Photographed(target, film), source => film.Wanted is FilmRole.Heat or FilmRole.Returned or FilmRole.PrintReturned ? Films.Planned(film).Made : source),
            ImageFilter.Worn film => Pass(target => Films.Worn(target, film)),
            ImageFilter.Burned film => Pass(target => Films.Burned(target, film), source => film.Heats ? Films.Planned(film).Made : source),
            ImageFilter.Captured captured => Pass(target => Sensors.Captured(target, captured), source => captured.Result == SensorResult.Picture ? source : Sensors.Planned(captured, source).Made),
            ImageFilter.NormalScores => Pass(static target => Answered(target, imaging_measurement_role.scores)),
            ImageFilter.Residual residual => Pass(target =>
                from reference in target.Scope.Image(residual.Reference)
                from estimate in target.Scope.Image(residual.Estimate)
                from before in reference.Colored
                from after in estimate.Colored
                let denoised = residual.Estimate is Picture.Denoised
                from fitted in IO.lift(Fault.Unless(!denoised || before == after, MetalReason.Mismatch, (before, after)))
                from restored in target.Scope.Dispatch(
                    new KernelRecord(ShaderFunction.ImagingResidualRestored) with { Constants = [(InternalMetalTypes.residual_constant_denoised, denoised.Flag)] },
                    target.Destination, [target.Source, reference, estimate])
                select restored),
            ImageFilter.BrightPass bright => Pass(target => Lenses.Selected(target, bright)),
            ImageFilter.Defocused lens => Pass(target => Lenses.Defocused(target, lens), source => lens.Gives.IsSome ? Lenses.Planned(lens, source).Made : source),
            ImageFilter.Smeared smeared => Pass(target => Smear(target, smeared)),
            ImageFilter.Brushwork brushwork => Pass(target => WarpMaps.Brushed(target, brushwork.Strokes)),
            ImageFilter.Glazed glazed => Pass(target => Panes.Glazed(target, glazed)),
            ImageFilter.Glare glare => Pass(target => Lenses.Glared(target, glare)),
            ImageFilter.LocalTone tone => Pass(target => LocalContrast.Toned(target, tone)),
            ImageFilter.Extremum extremum => Pass(target => Restoration.Extreme(target, extremum)),
            ImageFilter.NoiseReduction noise => Pass(target => Restoration.Quieted(target, noise)),
            ImageFilter.Defects defects => Pass(target => Restoration.Marked(target, defects)),
            ImageFilter.Repair repair => Pass(target => Restoration.Repaired(target, repair)),
            ImageFilter.Deblurred blurred => Pass(target => Restoration.Deblurred(target, blurred)),
            ImageFilter.FringeRemoval fringes => Pass(target => Restoration.Defringed(target, fringes)),
            ImageFilter.FlickerRemoval flicker => Pass(target => Restoration.Steadied(target, flicker)),
            ImageFilter.Foreground foreground => Pass(target => target.Scope.Record(nameof(Planners.imaging_foreground_plan), _ => new imaging_foreground {
                smoothness = foreground.Smoothness, edge_weight = foreground.EdgeWeight, sweeps = (uint)foreground.Sweeps,
            }, (foreground.Part.Map(cutout: imaging_foreground_role.cutout, subject: imaging_foreground_role.subject, backdrop: imaging_foreground_role.backdrop), target.Destination), [
                (imaging_foreground_role.picture, target.Source), (imaging_foreground_role.matte, foreground.Matte),
            ])),
            ImageFilter.Flattened flattened => Pass(target => Painting.Flatten(target, flattened)),
            ImageFilter.EdgeResponse { Operator: var edge } => Pass(target =>
                Correlate(target, edge.Kernels, edge.Strongest ? imaging_correlation_joining.strongest : imaging_correlation_joining.norm, edge.Gain)),
            ImageFilter.Canny canny => Pass(target => target.Scope.Record(nameof(Planners.imaging_edge_trace_plan), _ => new imaging_edge_trace {
                source = new imaging_edge_source {
                    measure = canny.Perceptual ? imaging_measure.perceived_lightness : imaging_measure.light, light = new Light_weights { rgb = new Vector3(1f / 3f) },
                },
                deviation = float.Max(0.5f, canny.Sigma.IfNone(1.6f)), low = canny.Low, high = canny.High, rounds = (uint)canny.HysteresisPasses.IfNone(1),
            }, (imaging_edge_trace_role.edges, target.Destination), [(imaging_edge_trace_role.scene, target.Source)])),
            ImageFilter.CoherentLines lines => Pass(target => target.Scope.Record(nameof(Planners.imaging_coherent_lines_plan), _ => new imaging_coherent_lines {
                ink = lines.Ink, paper = lines.Paper, light = new Light_weights { rgb = lines.Working.Luminance }, width = lines.Width, threshold = lines.Threshold, softness = lines.Softness,
                coherence = lines.Coherence, fill = lines.Fill, structure = new imaging_structure { deviation = (float)lines.Smoothing, faint = MediaTypes.imaging_structure_faint },
            }, (imaging_coherent_lines_role.drawing, target.Destination), [(imaging_coherent_lines_role.picture, target.Source), (imaging_coherent_lines_role.form, lines.Form)])),
            ImageFilter.EdgeMatte { Matte: var matte } edge => Pass(target =>
                IO.lift(Fault.Unless(edge.Reach is >= 0f and < float.PositiveInfinity, ImagingReason.Range, edge.Reach))
                .Bind(_ => target.Dispatch(KernelRecord.Of(new Edge_matte {
                    matte = new Threshold_matte {
                        foreground = matte.Foreground, background = matte.Background, threshold = matte.Threshold, softness = matte.Softness, luminance = matte.Working.Luminance,
                    },
                    reach = edge.Reach,
                }).Called(ShaderFunction.ImagingEdgeMatte), [target.Source]))),
            ImageFilter.Hatched hatched => Pass(target => Painting.Hatch(target, hatched)),
            ImageFilter.Stippled stippled => Pass(target => Painting.Stipple(target, stippled), source => stippled.Places ? Painting.Dots(stippled, source) : source),
            ImageFilter.Painted painted => Pass(target => Painting.Paint(target, painted)),
            ImageFilter.ReliefMap relief => Pass(target => Reliefs.Measured(target, relief), source => Reliefs.Halved(source, relief.Measure.Halved)),
            ImageFilter.Outlines outlines => Pass(target => Contours.Drawn(target, outlines)),
            ImageFilter.Guided guided => Pass(target => Guide(target, guided)),
        };

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent) Pass(Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>>? extent = null)
        => (encode, extent ?? Fin.Succ);

    // --- [REACH]

    [Description("How far a step over a picture of a size reads around a pixel, refused where the whole picture decides")]
    internal static Fin<EffectReach> Reach(PictureStep step, PixelExtent whole)
        => step switch {
            ImageFilter.Worn worn => Films.Reach(worn),
            ImageFilter filter => Planned(filter, whole).Bind(plan => plan.Reach(filter.GetType())),
            ProceduralField field => Planned(field, whole).Bind(plan => plan.Reach(field.GetType())),
            QuantizationScheme scheme => QuantizationKernels.Reach(scheme),
        };

    private static Fin<PlannedOperation> Planned(ImageFilter filter, PixelExtent whole)
        => filter switch {
            ImageFilter.Photographed film => Films.Planned(film),
            ImageFilter.Burned film => Films.Planned(film),
            ImageFilter.NoiseReduction noise => Restoration.Planned(noise),
            ImageFilter.Defects defects => Restoration.Planned(defects),
            ImageFilter.Repair repair => Restoration.Planned(repair),
            ImageFilter.Deblurred blurred => Restoration.Planned(blurred),
            ImageFilter.Glazed glazed => Panes.Planned(glazed),
            ImageFilter.Glare glare => Lenses.Planned(glare, whole),
            ImageFilter.Defocused lens => Lenses.Planned(lens, whole),
            ImageFilter.Captured captured => Sensors.Planned(captured, whole),
            ImageFilter.Smeared smeared => PlannedOperation.Asked(nameof(Planners.imaging_path_blur_plan), _ => Stated(smeared), whole, imaging_blur_role.picture, [
                imaging_blur_role.scene, .. smeared.Share.Map(static _ => imaging_blur_role.share).ToSeq(), .. smeared.Motion.Map(static _ => imaging_blur_role.motion).ToSeq(),
            ]),
            _ => Fault.Of(ImagingReason.Unsupported, filter.GetType()),
        };

    private static Fin<PlannedOperation> Planned(ProceduralField field, PixelExtent whole)
        => field switch {
            Reprojection.Blur blur => Reprojections.Planned(blur, whole),
            ProceduralField.Weather weather => Storms.Planned(weather, whole),
            PaneFrame pane => Storms.Planned(pane, whole),
            ProceduralField.Sea sea => Waters.Planned(sea, whole),
            _ => Fault.Of(ImagingReason.Unsupported, field.GetType()),
        };

    // --- [CONVOLUTION]

    private static IO<Unit> Blur(Target target, ImageFilter.Gaussian gaussian) {
        const float Softness = 0.25f;
        return target.Scope.Record(nameof(Planners.imaging_blur_plan), _ => new imaging_blur_work {
            blur = new imaging_blur {
                radius = new Vector2((float)gaussian.SigmaX, (float)gaussian.SigmaY) / Softness, opening = imaging_blur_opening.even, softness = Softness,
                edge = Edge(gaussian.Border),
            },
            frame = new imaging_blur_frame { pixel = 1f, reads = 256u, exact = 1 },
        }, (imaging_blur_role.picture, target.Destination), [(imaging_blur_role.scene, target.Source)]);
    }

    private static IO<Unit> Smear(Target target, ImageFilter.Smeared smeared)
        => target.Scope.Record(nameof(Planners.imaging_path_blur_plan), _ => Stated(smeared), (imaging_blur_role.picture, target.Destination), [
            (imaging_blur_role.scene, target.Source), (imaging_blur_role.share, smeared.Share), (imaging_blur_role.motion, smeared.Motion.Map(static held => held.Vectors)),
        ]);

    private static imaging_path_blur_work Stated(ImageFilter.Smeared smeared)
        => new() {
            blur = new imaging_path_blur {
                travel = smeared.Travel, center = smeared.Center, zoom = smeared.Zoom, spin = smeared.Spin, order = smeared.Order, roundness = smeared.Roundness, shutter = smeared.Shutter.Parameters(),
                reach = smeared.Reach, softness = smeared.Softness, dispersion = smeared.Dispersion, steadiness = smeared.Steadiness,
                edge = smeared.Border.Map(Edge).IfNone(imaging_blur_edge.normalize),
            },
            motion = smeared.Motion.Map(static held => held.Field).IfNone(default(motion_field)),
            frame = new imaging_blur_frame { pixel = 1f, reads = 256u, primaries = ColorEncoding.Linear(smeared.Working).Stored.primaries },
        };

    private static imaging_blur_edge Edge(WrapMode border)
        => border.Map(black: imaging_blur_edge.transparent, clamp: imaging_blur_edge.clamp, periodic: imaging_blur_edge.periodic, mirror: imaging_blur_edge.mirror);

    internal static unsafe IO<Unit> Correlate(Target target, Seq<ImageFilter.Correlation> kernels, imaging_correlation_joining joining, float gain = 1f) {
        float[] weights = [.. kernels.SelectMany(static kernel => kernel.Weights)];
        metal_wrap_mode_code beyond = kernels.Head.Map(static kernel => kernel.Border.Code).IfNone(metal_wrap_mode_code.clamp);
        return target.Scope.Record(nameof(Planners.imaging_correlation_plan), pins => new imaging_correlation {
            filters = pins.Of<imaging_correlation_filter>(kernels.Map(static kernel => new imaging_correlation_filter {
                width = (uint)kernel.Width, height = (uint)kernel.Height, left = -(kernel.Width / 2), top = -(kernel.Height / 2),
            }).ToArray()), filter_count = (nuint)kernels.Count,
            weights = pins.Of<float>(weights), weight_count = (nuint)weights.Length, joining = joining, gain = gain, across = beyond, down = beyond,
        }, (imaging_correlation_role.answer, target.Destination), [(imaging_correlation_role.picture, target.Source)]);
    }

    internal static IO<Unit> Convolved(CommandScope scope, MPSImage spread, WrapMode border, MPSImage source, MPSImage destination)
        => from taps in spread.Colored
           from convolved in scope.Record(nameof(Planners.imaging_convolution_plan), _ => new imaging_convolution {
               width = (uint)taps.Width, height = (uint)taps.Height, across = border.Code, down = border.Code, share = 1f, lanes = convolution_lanes.all,
           }, (imaging_convolution_role.picture, destination), [(imaging_convolution_role.scene, source), (imaging_convolution_role.spread, spread)])
           select convolved;

    private static Fin<(int Width, int Height, float[] Values)> Odd(ImageFilter.Dilate dilation)
        => from counted in Fault.Unless(
               dilation.Width > 0 && dilation.Height > 0 && (long)dilation.Width * dilation.Height == dilation.Probe.Length,
               ImagingReason.Miscounted, (dilation.Width, dilation.Height, dilation.Probe.Length))
           let width = dilation.Width | 1
           let height = dilation.Height | 1
           select (width, height, Range(0, checked(width * height))
               .Select(at => at / width < dilation.Height && at % width < dilation.Width ? dilation.Probe[at / width * dilation.Width + at % width] : float.MaxValue).ToArray());

    // --- [ORDER]

    internal static Work Plan(Picture.Sorted pass)
        => Work.Transform(pass.Input, pass.Order, static (scope, order, source, destination) => order switch {
            SortOrder.Keyed keyed => scope.Record(nameof(Planners.imaging_row_sort_plan), _ => new imaging_row_sort { channel = keyed.Descending ? -1 - keyed.Channel : 1 + keyed.Channel },
                (imaging_row_sort_role.sorted, destination), [(imaging_row_sort_role.table, source)]),
            SortOrder.Spans spans => Spanned(scope, spans, source, destination),
        }, stable: !Remembers(pass.Order));

    private static bool Remembers(SortOrder order) => order is SortOrder.Spans and ({ Margin: > 0f } or { Hold.IsSome: true });

    private static unsafe IO<Unit> Spanned(CommandScope scope, SortOrder.Spans spans, MPSImage source, MPSImage destination)
        => scope.Record(nameof(Planners.imaging_sort_plan), pins => new imaging_sort {
            spans = Runs(spans),
            motion = pins.Of(spans.Motion.Map(static motion => new ReadOnlyMemory<motion_field>([motion.Field])).IfNone(default(ReadOnlyMemory<motion_field>))),
            hold = spans.Hold.Map(static hold => (float)hold.Time.TotalSeconds).IfNone(0f), interval = spans.Hold.Map(static hold => (float)hold.Interval.TotalSeconds).IfNone(0f),
        }, (imaging_sort_role.picture, destination), [
            (imaging_sort_role.scene, source), (imaging_sort_role.mask, spans.Within), (imaging_sort_role.share, spans.Weight),
            (imaging_sort_role.motion, spans.Motion.Map(static motion => motion.Vectors)),
        ], keeps: Remembers(spans));

    private static Spans_parameters Runs(SortOrder.Spans spans)
        => new() {
            measure = spans.Measure, stops = spans.Stops.Flag, encoding = spans.Encoding.Stored, light = new Light_weights { rgb = spans.Encoding.Gamut.Luminance },
            low = spans.Low, high = spans.High, margin = spans.Margin, descending = spans.Descending.Flag, jitter = spans.Jitter, length = (uint)spans.Length,
            raggedness = spans.Raggedness, angle = (float)spans.Heading.Radians, share = spans.Share, seed = spans.Seed.Parameters(),
        };

    private static unsafe IO<Unit> Answered(Target target, imaging_measurement_role role, Option<imaging_running_sum> sum = default)
        => target.Scope.Record(nameof(Planners.imaging_measurement_plan), pins => new imaging_measurement {
            rows = pins.Of<Imaging_measured>(new[] {
                Statistics.Colors(Statistics.Whole(target.Extent), None, stored: true) with {
                    alpha = metal_pixel_alpha.opaque, light = new Light_weights { rgb = new Vector3(1f / 3f) },
                    measures = new imaging_measures { x = imaging_measure.red, y = imaging_measure.green, z = imaging_measure.blue, w = imaging_measure.light },
                },
            }),
            row_count = 1,
            sum = pins.Of(sum.Map(static lines => new ReadOnlyMemory<imaging_running_sum>([lines])).IfNone(default(ReadOnlyMemory<imaging_running_sum>))),
        }, (role, target.Destination), [(imaging_measurement_role.picture, target.Source)], size: target.Extent);

    // --- [RESIZING]

    private static IO<Unit> Resize(Target target, ImageFilter.Scale scale, PixelContent content)
        => Resized(target.Scope, target.Source, target.Destination, new imaging_resizing {
            region = scale.Region.Map(Statistics.Region).IfNone(default(Sample_region)), origin = scale.Window.Corner, whole = scale.Window.Size,
            shrinking = scale.Shrinking.Parameters(), growing = scale.Growing.Parameters(), across = scale.Border.Across.Code, down = scale.Border.Down.Code,
            pixels = new metal_pixel_encoding { encoding = content.Encoding.Map(static held => held.Stored).IfNone(default(shading_color_encoding)), alpha = content.Code() },
            numbers = (scale.Apart || content is PixelContent.Values).Flag,
        });

    [Description("Numbers a pass holds, at another size")]
    internal static IO<MPSImage> Resized(CommandScope scope, MPSImage source, PixelExtent extent)
        => (source.Width, source.Height) == ((nuint)extent.Width, (nuint)extent.Height)
            ? IO.pure(source)
            : from held in scope.Scratch(extent, (int)source.FeatureChannels)
              from resized in Resized(scope, source, held, new imaging_resizing {
                  shrinking = Resampling.Linear.Parameters(), growing = Resampling.Linear.Parameters(), across = metal_wrap_mode_code.clamp, down = metal_wrap_mode_code.clamp, numbers = 1u,
              })
              select (MPSImage)held;

    private static IO<Unit> Resized(CommandScope scope, MPSImage source, MPSImage destination, imaging_resizing stated)
        => scope.Record(nameof(Planners.imaging_resizing_plan), _ => stated with { columns = (uint)source.Width, rows = (uint)source.Height },
            (imaging_resizing_role.resized, destination), [(imaging_resizing_role.picture, source)]);

    // --- [EDGES]

    private static IO<Unit> Guide(Target target, ImageFilter.Guided guided)
        => target.Scope.Record(nameof(Planners.imaging_guided_filter_plan), _ => new imaging_guided_filter {
            guide = new Guide_measure { light = new Light_weights { rgb = guided.Working.Luminance }, color = guided.Color, black = guided.Black },
            tolerance = guided.Tolerance, radius = (uint)guided.Radius, reduction = (uint)guided.Downsample.IfNone(0), scalar = guided.Scalar.Flag,
        }, (imaging_guided_role.smoothed, target.Destination), [
            (imaging_guided_role.picture, target.Source), (imaging_guided_role.guide, guided.Guide), (imaging_guided_role.weights, guided.Weights),
        ]);
}

internal static class LocalContrast {
    internal static unsafe IO<Unit> Toned(Target target, ImageFilter.LocalTone filter) {
        Option<Picture> given = filter.Haze.Bind(static removal => removal.Veil);
        return target.Scope.Record(nameof(Planners.imaging_local_tone_plan), pins => new Tone_by_area {
            tone = new Local_tone {
                light = new Light_weights { rgb = filter.Working.Luminance }, pivot = float.Log2(filter.Pivot), contrast = filter.Contrast, lift = filter.Lift, reach = filter.Reach,
                detail = filter.Detail, edge = filter.Edge, noise = filter.Noise, darkest = filter.Range.Low, brightest = filter.Range.High,
                equalization = filter.Equalization.Map(static tiles => tiles.Parameters(tiles.Range.Low, tiles.Range.High - tiles.Range.Low)).IfNone(default(Tone_equalization)),
                haze = filter.Haze.Map(static removal => removal.Parameters(removal.Air.IfNone(Vector3.One))).IfNone(default(Haze)),
            },
            gains = pins.Of<Detail_gain>(filter.Gains.Map(static band => new Detail_gain { width = band.Width, gain = band.Gain }).ToArray()), gain_count = (nuint)filter.Gains.Count,
            area = filter.Area, veil = filter.Haze.Bind(static removal => removal.VeilWidth).IfNone(given.IsSome ? 0f : 1f / 64f),
            measures_air = filter.Haze.Exists(static removal => removal.Air.IsNone).Flag,
        }, (local_tone_role.picture, target.Destination), [(local_tone_role.scene, target.Source), (local_tone_role.veil, given)]);
    }
}
