using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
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

    [Description("A picture of this size in the format it has, for a plan that takes whole numbers")]
    internal IO<IMTLTexture> Held(Picture pass)
        => from texture in Scope.Texture(pass)
           from matched in IO.lift(Fault.Unless((texture.Width, texture.Height) == ((nuint)Extent.Width, (nuint)Extent.Height),
               MetalReason.Mismatch, (texture.Width, texture.Height, Extent)))
           select texture;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filtering {
    // --- [PLANNING]

    internal static Work Plan(Picture.Filtered pass) {
        (Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>> extent, Seq<Picture> lights) = Program(pass.Filter);
        return Work.Transform(pass.Input, (pass.Filter, lights), (scope, _, source, destination) => source.Colored.Bind(extent => encode(new Target(scope, source, destination, extent))),
            (_, source) => extent(source), stable: pass.Filter is not (ImageFilter.Hatched { Motion.IsSome: true } or ImageFilter.Stippled { Dots.Following: true }));
    }

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent, Seq<Picture> Lights) Program(ImageFilter filter)
        => filter switch {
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
            ImageFilter.Scale scale => Pass(target => Resample(target, scale), _ => scale.Extent),
            ImageFilter.Transpose => Pass(static target => target.Scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageTranspose(device), target.Source, target.Destination),
                static source => source.Transposed),
            ImageFilter.CumulativeSum sum => Pass(target => IO.lift(Fault.Unless(sum.Axis is 0 or 1, ImagingReason.Range, sum.Axis)).Bind(_ =>
                Answered(target, imaging_measurement_role.sums, new imaging_running_sum { upright = (uint)sum.Axis, exclusive = sum.Exclusive.Flag }))),
            ImageFilter.Photographed film => Pass(target => Films.Photographed(target, film)),
            ImageFilter.Worn film => Pass(target => Films.Worn(target, film)),
            ImageFilter.Burned burned => Pass(target => Films.Burned(target, burned)),
            ImageFilter.Captured captured => Pass(target => Sensors.Captured(target, captured)),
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
            ImageFilter.Ghosts ghosts => Pass(target => target.Scope.Image(ghosts.Wide).Bind(wide => target.Scope.Dispatch(KernelRecord.Of(ghosts.Parameters()), target.Destination, [target.Source, wide]))),
            ImageFilter.Defocused lens => Pass(target => Lenses.Defocused(target, lens)),
            ImageFilter.Glazed glazed => Pass(target => Panes.Glazed(target, glazed)),
            ImageFilter.Glare glare => Pass(target => Lenses.Glared(target, glare)),
            ImageFilter.LocalTone tone => Pass(target => LocalContrast.Toned(target, tone)),
            ImageFilter.Extremum extremum => Pass(target => Restoration.Extreme(target, extremum)),
            ImageFilter.NoiseReduction noise => Pass(target => Restoration.Quieted(target, noise)),
            ImageFilter.DefectRepair defects => Pass(target => Restoration.Repaired(target, defects)),
            ImageFilter.Repair repair => Pass(target => target.Read(repair.Holes).Bind(holes => Restoration.Filled(target, repair.Filling, holes))),
            ImageFilter.FringeRemoval fringes => Pass(target => Restoration.Defringed(target, fringes)),
            ImageFilter.FlickerRemoval flicker => Pass(target => Restoration.Steadied(target, flicker)),
            ImageFilter.Foreground foreground => Pass(target => target.Read(foreground.Matte).Bind(matte =>
                target.Scope.Record(nameof(Planners.imaging_foreground_plan), _ => new imaging_foreground {
                    smoothness = foreground.Smoothness, edge_weight = foreground.EdgeWeight, sweeps = (uint)foreground.Sweeps,
                }, target.Extent, ((uint)foreground.Part.Map(
                    cutout: imaging_foreground_role.cutout, subject: imaging_foreground_role.subject, backdrop: imaging_foreground_role.backdrop), target.Destination), [
                    ((uint)imaging_foreground_role.picture, Some(target.Source)), ((uint)imaging_foreground_role.matte, Some(matte)),
                ]))),
            ImageFilter.Flattened flattened => Pass(target => Painting.Flatten(target, flattened)),
            ImageFilter.EdgeResponse { Operator: var edge } => Pass(target =>
                Correlate(target, edge.Kernels, edge.Strongest ? imaging_correlation_joining.strongest : imaging_correlation_joining.norm, edge.Gain)),
            ImageFilter.Canny canny => Pass(target => target.Scope.Record(nameof(Planners.imaging_edge_trace_plan), _ => new imaging_edge_trace {
                source = new imaging_edge_source {
                    measure = canny.Perceptual ? imaging_measure.perceived_lightness : imaging_measure.light, light = new Light_weights { rgb = new Vector3(1f / 3f) },
                },
                deviation = float.Max(0.5f, canny.Sigma.IfNone(1.6f)), low = canny.Low, high = canny.High, rounds = (uint)canny.HysteresisPasses.IfNone(1),
            }, target.Extent, ((uint)imaging_edge_trace_role.edges, target.Destination), [((uint)imaging_edge_trace_role.scene, Some(target.Source))])),
            ImageFilter.Lines lines => Pass(target => Contours.Line(target, lines), lights: lines.Underlay.IsSome ? [lines.Line] : [lines.Line, lines.Under]),
            ImageFilter.CoherentLines lines => Pass(target => target.Scope.Record(nameof(Planners.imaging_coherent_lines_plan), _ => new imaging_coherent_lines {
                ink = lines.Ink, paper = lines.Paper, light = new Light_weights { rgb = lines.Working.Luminance }, width = lines.Width, threshold = lines.Threshold, softness = lines.Softness,
                coherence = lines.Coherence, fill = lines.Fill, structure = new imaging_structure { deviation = (float)lines.Smoothing, faint = MediaTypes.imaging_structure_faint },
            }, target.Extent, ((uint)imaging_coherent_lines_role.drawing, target.Destination), [((uint)imaging_coherent_lines_role.picture, Some(target.Source))])),
            ImageFilter.EdgeMatte { Matte: var matte } edge => Pass(target =>
                IO.lift(Fault.Unless(edge.Reach is >= 0f and < float.PositiveInfinity, ImagingReason.Range, edge.Reach))
                .Bind(_ => target.Dispatch(KernelRecord.Of(new Edge_matte {
                    matte = new Threshold_matte {
                        foreground = matte.Foreground, background = matte.Background, threshold = matte.Threshold, softness = matte.Softness, luminance = matte.Working.Luminance,
                    },
                    reach = edge.Reach,
                }).Called(ShaderFunction.ImagingEdgeMatte), [target.Source]))),
            ImageFilter.Hatched hatched => Pass(target => Painting.Hatch(target, hatched)),
            ImageFilter.Stippled stippled => Pass(target => Painting.Stipple(target, stippled)),
            ImageFilter.Painted painted => Pass(target => Painting.Paint(target, painted)),
            ImageFilter.ReliefMap relief => Pass(target => Reliefs.Measured(target, relief), source => Reliefs.Halved(source, relief.Measure.Halved)),
            ImageFilter.Outlines outlines => Pass(target => Contours.Outline(target, outlines), lights: outlines.Strokes.Map(static stroke => stroke.Color).Add(outlines.Paper)),
            ImageFilter.Guided guided => Pass(target => Guide(target, guided)),
        };

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent, Seq<Picture> Lights) Pass(
        Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>>? extent = null, Seq<SignalLight> lights = default)
        => (encode, extent ?? Fin.Succ, lights.Map(ColorKernels.Lit));

    // --- [CONVOLUTION]

    private static IO<Unit> Blur(Target target, ImageFilter.Gaussian gaussian) {
        const float Softness = 0.25f;
        return target.Scope.Record(nameof(Planners.imaging_blur_plan), _ => new imaging_blur_work {
            blur = new imaging_blur {
                radius = new Vector2((float)gaussian.SigmaX, (float)gaussian.SigmaY) / Softness, opening = imaging_blur_opening.even, softness = Softness,
                edge = gaussian.Border.Map(black: imaging_blur_edge.transparent, clamp: imaging_blur_edge.clamp, periodic: imaging_blur_edge.periodic, mirror: imaging_blur_edge.mirror),
            },
            frame = new imaging_blur_frame { pixel = 1f, reads = 256u, exact = 1 },
        }, target.Extent, ((uint)imaging_blur_role.picture, target.Destination), [((uint)imaging_blur_role.scene, Some(target.Source))]);
    }

    internal static unsafe IO<Unit> Correlate(Target target, Seq<ImageFilter.Correlation> kernels, imaging_correlation_joining joining, float gain = 1f) {
        float[] weights = [.. kernels.SelectMany(static kernel => kernel.Weights)];
        metal_wrap_mode_code beyond = kernels.Head.Map(static kernel => kernel.Border.Code).IfNone(metal_wrap_mode_code.clamp);
        return target.Scope.Record(nameof(Planners.imaging_correlation_plan), pins => new imaging_correlation {
            filters = pins.Of<imaging_correlation_filter>(kernels.Map(static kernel => new imaging_correlation_filter {
                width = (uint)kernel.Width, height = (uint)kernel.Height, left = -(kernel.Width / 2), top = -(kernel.Height / 2),
            }).ToArray()), filter_count = (nuint)kernels.Count,
            weights = pins.Of<float>(weights), weight_count = (nuint)weights.Length, joining = joining, gain = gain, across = beyond, down = beyond,
        }, target.Extent, ((uint)imaging_correlation_role.answer, target.Destination), [((uint)imaging_correlation_role.picture, Some(target.Source))]);
    }

    internal static IO<Unit> Convolved(CommandScope scope, MPSImage spread, WrapMode border, MPSImage source, MPSImage destination)
        => from extent in source.Colored
           from taps in spread.Colored
           from convolved in scope.Record(nameof(Planners.imaging_convolution_plan), _ => new imaging_convolution {
               width = (uint)taps.Width, height = (uint)taps.Height, across = border.Code, down = border.Code, share = 1f, lanes = convolution_lanes.all,
           }, extent, ((uint)imaging_convolution_role.picture, destination),
               [((uint)imaging_convolution_role.scene, Some(source)), ((uint)imaging_convolution_role.spread, Some(spread))])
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
        => Work.Transform(pass.Input, pass.Order, static (scope, order, source, destination) => source.Colored.Bind(extent => order switch {
            SortOrder.Keyed keyed => scope.Record(
                nameof(Planners.imaging_row_sort_plan), _ => new imaging_row_sort { channel = keyed.Descending ? -1 - keyed.Channel : 1 + keyed.Channel }, extent,
                ((uint)imaging_row_sort_role.sorted, destination), [((uint)imaging_row_sort_role.table, Some(source))]),
            SortOrder.Spans spans => Spanned(scope, spans, extent, source, destination),
        }), stable: !Remembers(pass.Order));

    private static bool Remembers(SortOrder order) => order is SortOrder.Spans and ({ Margin: > 0f } or { Hold.IsSome: true });

    private static unsafe IO<Unit> Spanned(CommandScope scope, SortOrder.Spans spans, PixelExtent extent, MPSImage source, MPSImage destination)
        => from mask in spans.Within.Traverse(scope.Image).As()
           from share in spans.Weight.Traverse(scope.Image).As()
           from vectors in spans.Motion.Traverse(motion => scope.Image(motion.Vectors)).As()
           from stream in Remembers(spans) ? scope.Kept(typeof(SortOrder)).Map(Some) : IO.pure(Option<GraphicsStream>.None)
           from sorted in scope.Record(nameof(Planners.imaging_sort_plan), pins => new imaging_sort {
               spans = Runs(spans),
               motion = pins.Of(spans.Motion.Map(static motion => new ReadOnlyMemory<motion_field>([motion.Field])).IfNone(default(ReadOnlyMemory<motion_field>))),
               hold = spans.Hold.Map(static hold => (float)hold.Time.TotalSeconds).IfNone(0f), interval = spans.Hold.Map(static hold => (float)hold.Interval.TotalSeconds).IfNone(0f),
           }, extent, ((uint)imaging_sort_role.picture, destination), [
               ((uint)imaging_sort_role.scene, Some(source)), ((uint)imaging_sort_role.mask, mask), ((uint)imaging_sort_role.share, share), ((uint)imaging_sort_role.motion, vectors),
           ], stream)
           select sorted;

    private static Spans_parameters Runs(SortOrder.Spans spans)
        => new() {
            measure = spans.Measure, stops = spans.Stops.Flag, encoding = spans.Encoding.Stored, light = new Light_weights { rgb = spans.Encoding.Gamut.Luminance },
            low = spans.Low, high = spans.High, margin = spans.Margin, descending = spans.Descending.Flag, jitter = spans.Jitter, length = (uint)spans.Length,
            raggedness = spans.Raggedness, angle = (float)spans.Heading.Radians, share = spans.Share, seed = new metal_seed_parameters { seed = spans.Seed },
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
        }, target.Extent, ((uint)role, target.Destination), [((uint)imaging_measurement_role.picture, Some(target.Source))]);

    // --- [RESAMPLING]

    private static IO<Unit> Resample(Target target, ImageFilter.Scale scale)
        => scale.Sampling.Switch((Target: target, scale.Extent),
            nearest: static state => Resampled(state.Target, Sampling.Nearest),
            linear: static state => Bilinear(state.Target.Scope, state.Target.Source, state.Target.Destination),
            cubic: static state => Resampled(state.Target, Sampling.Cubic),
            lanczos: static state => state.Extent.Width < state.Target.Extent.Width || state.Extent.Height < state.Target.Extent.Height
                ? state.Target.Scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageLanczosScale(d), state.Target.Source, state.Target.Destination)
                : Resampled(state.Target, Sampling.Lanczos));

    private static IO<Unit> Bilinear(CommandScope scope, MPSImage source, MPSImage destination)
        => scope.Encode(MPSImageEdgeMode.Clamp, static device => new MPSImageBilinearScale(device), source, destination);

    internal static IO<MPSImage> Bilinear(CommandScope scope, MPSImage source, PixelExtent extent)
        => (source.Width, source.Height) == ((nuint)extent.Width, (nuint)extent.Height)
            ? IO.pure(source)
            : from temporary in scope.Scratch(extent, (int)source.FeatureChannels)
              from sampled in Bilinear(scope, source, temporary)
              select (MPSImage)temporary;

    private static IO<Unit> Resampled(Target target, Sampling sampling)
        => WarpMaps.Drawn(target.Scope, target.Source, target.Destination, new Warp { Sampler = new(sampling, WrapMode.Clamp, WrapMode.Clamp), Taps = 256 });

    // --- [EDGES]

    internal static IO<MPSImage> Structure(Target target, double smoothing, Seq<(Structure_source Kind, Picture Picture)> guides = default) {
        return from strokes in Read(Structure_source.vectors)
               from positions in Read(Structure_source.positions)
               from pictures in Read(Structure_source.picture)
               from told in IO.lift(Fault.Unless(strokes.Count <= 1 && positions.Count <= 1 && pictures.Count <= 2, ImagingReason.Unsupported, guides.Map(static guide => guide.Kind)))
               from form in target.Scratch
               from measured in target.Scope.Record(nameof(Planners.imaging_structure_plan), _ => new imaging_structure { deviation = (float)smoothing, faint = MediaTypes.imaging_structure_faint }, target.Extent,
                   ((uint)imaging_structure_role.form, form), [
                       ((uint)imaging_structure_role.strokes, strokes.Head), ((uint)imaging_structure_role.positions, positions.Head),
                       ((uint)imaging_structure_role.normals, pictures.Count is 2 ? pictures.Head : None),
                       ((uint)imaging_structure_role.picture, guides.IsEmpty ? Some(target.Source) : pictures.Last),
                   ])
               select (MPSImage)form;

        IO<Seq<MPSImage>> Read(Structure_source kind) => guides.Filter(guide => guide.Kind == kind).MapM(guide => target.Scope.Image(guide.Picture)).As();
    }

    private static IO<Unit> Guide(Target target, ImageFilter.Guided guided)
        => from guide in target.Scope.Image(guided.Guide)
           from weights in guided.Weights.Traverse(target.Read).As()
           from smoothed in target.Scope.Record(nameof(Planners.imaging_guided_filter_plan), _ => new imaging_guided_filter {
               guide = new Guide_measure { light = new Light_weights { rgb = guided.Working.Luminance }, color = guided.Color, black = guided.Black },
               tolerance = guided.Tolerance, radius = (uint)guided.Radius, reduction = (uint)guided.Downsample.IfNone(0), scalar = guided.Scalar.Flag,
           }, target.Extent, ((uint)imaging_guided_role.smoothed, target.Destination), [
               ((uint)imaging_guided_role.picture, Some(target.Source)), ((uint)imaging_guided_role.guide, Some(guide)), ((uint)imaging_guided_role.weights, weights),
           ])
           select smoothed;
}

internal static class LocalContrast {
    internal static unsafe IO<Unit> Toned(Target target, ImageFilter.LocalTone filter)
        => (from given in filter.Haze.Bind(static removal => removal.Veil).Traverse(target.Read).As()
            from toned in target.Scope.Record(nameof(Planners.imaging_local_tone_plan), pins => new Tone_by_area {
                tone = new Local_tone {
                    light = new Light_weights { rgb = filter.Working.Luminance }, pivot = float.Log2(filter.Pivot), contrast = filter.Contrast, lift = filter.Lift, reach = filter.Reach,
                    detail = filter.Detail, edge = filter.Edge, noise = filter.Noise, darkest = filter.Range.Low, brightest = filter.Range.High,
                    equalization = filter.Equalization.Map(static tiles => tiles.Parameters(tiles.Range.Low, tiles.Range.High - tiles.Range.Low)).IfNone(default(Tone_equalization)),
                    haze = filter.Haze.Map(static removal => removal.Parameters(removal.Air.IfNone(Vector3.One))).IfNone(default(Haze)),
                },
                gains = pins.Of<Detail_gain>(filter.Gains.Map(static band => new Detail_gain { width = band.Width, gain = band.Gain }).ToArray()), gain_count = (nuint)filter.Gains.Count,
                area = filter.Area, veil = filter.Haze.Bind(static removal => removal.VeilWidth).IfNone(given.IsSome ? 0f : 1f / 64f),
                measures_air = filter.Haze.Exists(static removal => removal.Air.IsNone).Flag,
            }, target.Extent, ((uint)local_tone_role.picture, target.Destination), [
                ((uint)local_tone_role.scene, Some(target.Source)), ((uint)local_tone_role.veil, given),
            ])
            select toned).Bracket();
}
