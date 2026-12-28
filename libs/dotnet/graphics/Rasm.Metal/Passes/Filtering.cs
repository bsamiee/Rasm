using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filtering {
    // --- [PLANNING]

    internal static Work Plan(Picture.Filtered pass) {
        (Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>> extent, Seq<Picture> lights) = Program(pass.Filter);
        return Work.Transform(pass.Input, (pass.Filter, lights), (scope, _, source, destination) => Apply(scope, source, destination, encode),
            (_, source) => extent(source));
    }

    internal static IO<Unit> Encode(CommandScope scope, ImageFilter filter, MPSImage source, MPSImage destination)
        => Apply(scope, source, destination, Program(filter).Encode);

    private static IO<Unit> Apply(CommandScope scope, MPSImage source, MPSImage destination, Func<Target, IO<Unit>> encode)
        => source.Colored.Bind(extent => encode(new Target(scope, source, destination, extent)));

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent, Seq<Picture> Lights) Program(ImageFilter filter)
        => filter switch {
            ImageFilter.Gaussian gaussian => Pass(target => Blur(target, gaussian.SigmaX, gaussian.SigmaY, gaussian.Border)),
            ImageFilter.Separable separable => Pass(target => Separate(target, separable)),
            ImageFilter.Correlation correlation => Pass(target => Correlate(target, correlation)),
            ImageFilter.Box box => Pass(target => IO.lift(PixelExtent.Validated(box.Width, box.Height)).Bind(window =>
                int.IsOddInteger(window.Width) && int.IsOddInteger(window.Height)
                    ? target.Scope.Encode(MPSImageEdgeMode.Clamp, window, static (device, size) => new MPSImageBox(device, (nuint)size.Width, (nuint)size.Height),
                        target.Source, target.Destination)
                    : Separate(target, new ImageFilter.Separable([.. Enumerable.Repeat(1d / window.Width, window.Width)],
                        [.. Enumerable.Repeat(1d / window.Height, window.Height)], WrapMode.Clamp)))),
            ImageFilter.Integral integral => Pass(target => Integral(target, integral.Squares)),
            ImageFilter.Slopes slopes => Pass(target =>
                IO.lift(Fault.Unless(slopes.Reach > 0f && float.IsNormal(slopes.Reach), ImagingReason.Range, slopes))
                .Bind(_ => target.Scope.Dispatch(KernelRecord.Of(new Relief_slopes { reach = slopes.Reach }), target.Destination, [target.Source]))),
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
            ImageFilter.RowMinimum => Pass(static target => target.Scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageReduceRowMin(device), target.Source, target.Destination),
                static source => PixelExtent.Validated(2, source.Height)),
            ImageFilter.Film film => Pass(target => Films.Photographed(target, film)),
            ImageFilter.FilmGate gate => Pass(target => Films.Gated(target, gate)),
            ImageFilter.Captured captured => Pass(target => Sensors.Captured(target, captured)),
            ImageFilter.NormalScores => Pass(static target => Answered(target, imaging_measurement_role.scores)),
            ImageFilter.Bloom bloom => Pass(target => {
                return IO.lift(Fault.Unless(
                    bloom.Levels >= 0 && bloom.Core is >= 0f and < float.PositiveInfinity && bloom.Falloff is >= 0f and < float.PositiveInfinity
                        && bloom.OutermostWeight is >= 0f and <= 1f && bloom.OutlierSuppressionLevels >= 0
                        && float.IsFinite(bloom.Tint.X) && float.IsFinite(bloom.Tint.Y) && float.IsFinite(bloom.Tint.Z), ImagingReason.Range, bloom)).Bind(Encode);

                IO<Unit> Encode(Unit _) {
                    int limit = 32 - int.LeadingZeroCount(int.Max(target.Extent.Width, target.Extent.Height) - 1);
                    int count = int.Min(limit, bloom.Levels);
                    float decay = float.Exp2(-bloom.Falloff);
                    return count is 0
                        ? target.Scope.Copy(target.Source, target.Destination, target.Extent)
                        : (from pyramid in Resampling.Pyramid(target.Extent, target.Source, count, count, Downsample)
                           from merged in toSeq(Range(0, count)).Rev().FoldM((pyramid[^1].Image, 0f),
                               (coarse, level) => Merge(pyramid[level], coarse, level))
                           select unit).Bracket();

                    IO<(MPSImage Image, float Halo)> Merge((PixelExtent Extent, MPSImage Image) fine, (MPSImage Image, float Halo) coarse, int level)
                        => from output in level is 0 ? IO.pure(target.Destination) : target.Scope.Scratch(fine.Extent).Map<MPSImage>(static image => image)
                           let halo = decay * ((level == count - 1 ? bloom.OutermostWeight : 1f) + coarse.Halo)
                           from encoded in target.Scope.Dispatch(KernelRecord.Of(new Bloom_merge {
                               weight = halo is 0f ? 0f : halo / (halo + (level is 0 ? bloom.Core : 1f)), tint = level is 0 ? bloom.Tint : Vector3.One,
                           }), output, [fine.Image, coarse.Image])
                           select (output, halo);
                }

                IO<MPSImage> Downsample(MPSImage image, PixelExtent size, int level)
                    => from coarse in target.Scope.Scratch(size)
                       from encoded in target.Scope.Dispatch(KernelRecord.Of(new Bloom_downsample { weighted = (level < bloom.OutlierSuppressionLevels).Flag }), coarse, [image])
                       select (MPSImage)coarse;
            }),
            ImageFilter.Residual residual => Pass(target =>
                from reference in target.Scope.Image(residual.Reference)
                from estimate in target.Scope.Image(residual.Estimate)
                from before in reference.Colored
                from after in estimate.Colored
                let denoised = residual.Estimate is Picture.Denoised
                from fitted in IO.lift(Fault.Unless(!denoised || before == after, MetalReason.Mismatch, (before, after)))
                from restored in target.Scope.Dispatch(
                    new KernelRecord(ShaderFunction.ImagingResidualRestored) with { Constants = [((int)InternalMetalTypes.residual_constant_denoised, denoised.Flag)] },
                    target.Destination, [target.Source, reference, estimate])
                select restored),
            ImageFilter.Ghosts ghosts => Pass(target => target.Scope.Image(ghosts.Wide).Bind(wide => target.Scope.Dispatch(KernelRecord.Of(ghosts.Parameters()), target.Destination, [target.Source, wide]))),
            ImageFilter.BokehGather gather => Pass(target => Defocus.Gather(target, gather)),
            ImageFilter.LocalTone tone => Pass(target => LocalContrast.Toned(target, tone)),
            ImageFilter.Extremum extremum => Pass(target => Restoration.Extreme(target, extremum)),
            ImageFilter.NoiseReduction noise => Pass(target => Restoration.Quieted(target, noise)),
            ImageFilter.DefectRepair defects => Pass(target => Restoration.Repaired(target, defects)),
            ImageFilter.Repair repair => Pass(target => target.Read(repair.Holes).Bind(holes => Restoration.Filled(target, repair.Filling, holes))),
            ImageFilter.FringeRemoval fringes => Pass(target => Restoration.Defringed(target, fringes)),
            ImageFilter.FlickerRemoval flicker => Pass(target => Restoration.Steadied(target, flicker)),
            ImageFilter.Foreground foreground => Pass(target => Restoration.Parted(target, foreground)),
            ImageFilter.KuwaharaSectors sectors => Pass(target => Sectors(target, sectors)),
            ImageFilter.EdgeResponse response => Pass(target => Respond(target, response.Operator)),
            ImageFilter.Canny canny => Pass(target => CoreImageRendering.Canny(target, canny)),
            ImageFilter.Lines lines => Pass(target => Contours.Line(target, lines), lights: lines.Underlay.IsSome ? [lines.Line] : [lines.Line, lines.Under]),
            ImageFilter.CoherentLines lines => Pass(target => Inked(target, lines)),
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
            ImageFilter.Watercolor wash => Pass(target => Painting.Wash(target, wash)),
            ImageFilter.ReliefMap relief => Pass(target => Reliefs.Measured(target, relief), source => Reliefs.Halved(source, relief.Measure.Halved)),
            ImageFilter.Outlines outlines => Pass(target => Contours.Outline(target, outlines), lights: outlines.Strokes.Map(static stroke => stroke.Color).Add(outlines.Paper)),
            ImageFilter.Guided guided => Pass(target => Guide(target, guided)),
        };

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent, Seq<Picture> Lights) Pass(
        Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>>? extent = null, Seq<SignalLight> lights = default)
        => (encode, extent ?? Fin.Succ, lights.Map(ColorKernels.Lit));

    // --- [CONVOLUTION]

    private static IO<Unit> Integral(Target target, bool squares)
        => squares
            ? target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageIntegralOfSquares(d), target.Source, target.Destination)
            : target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageIntegral(d), target.Source, target.Destination);

    internal static IO<Unit> Blur(Target target, double sigmaX, double sigmaY, WrapMode border) {
        int levelX = Decimation(sigmaX, target.Extent.Width, border);
        int levelY = Decimation(sigmaY, target.Extent.Height, border);
        bool coarse = levelX > 0 || levelY > 0;
        return sigmaX == sigmaY && sigmaX is >= 0.5d and <= 4d && border == WrapMode.Clamp
            ? target.Scope.Encode(MPSImageEdgeMode.Clamp, (float)sigmaX, static (device, sigma) => new MPSImageGaussianBlur(device, sigma),
                target.Source, target.Destination)
            : (from support in IO.lift(ImageFilter.TapsWithin(4d * sigmaX).Bind(_ => ImageFilter.TapsWithin(4d * sigmaY)))
               from reduced in Reduced(target, levelX, levelY)
               let coarseX = CoarseSigma(sigmaX, target.Extent.Width, reduced.Extent.Width, levelX)
               let coarseY = CoarseSigma(sigmaY, target.Extent.Height, reduced.Extent.Height, levelY)
               from row in IO.lift(ImageFilter.Gaussian.Weights(coarseX))
               from column in coarseY == coarseX ? IO.pure(row) : IO.lift(ImageFilter.Gaussian.Weights(coarseY))
               from blurred in coarse ? target.Scope.Scratch(reduced.Extent, (int)target.Source.FeatureChannels).Map<MPSImage>(static image => image)
                   : IO.pure(target.Destination)
               from filtered in Separate(new Target(target.Scope, reduced.Image, blurred, reduced.Extent), new ImageFilter.Separable(row, column, border))
               from upsampled in coarse ? target.Scope.Dispatch(new KernelRecord(ShaderFunction.ImagingCubicUpsample), target.Destination, [blurred]) : IO.pure(unit)
               select upsampled).Bracket();
    }

    private static IO<(PixelExtent Extent, MPSImage Image)> Reduced(Target target, int levelX, int levelY)
        => Resampling.Pyramid(target.Extent, target.Source, levelX, levelY, (image, next, step) =>
            from coarse in Resampling.Bilinear(target.Scope, image, next)
            from freed in IO.lift(() => step > 0 && image is MPSTemporaryImage owned ? owned.Free() : unit)
            select coarse).Map(static levels => levels[^1]);

    private static int Decimation(double sigma, int extent, WrapMode border)
        => border == WrapMode.Clamp && sigma > 4d
            ? int.Min(int.Max(1, (int)double.Floor(double.Log2(sigma / 3d))), int.Max(0, double.ILogB(extent) - 5))
            : 0;

    private static double CoarseSigma(double sigma, int full, int coarse, int levels) {
        double scale = (double)full / coarse;
        return levels is 0 ? sigma : double.Sqrt(double.Max(sigma * sigma - (5d * scale * scale - 1d) / 12d, 0d)) / scale;
    }

    private static IO<Unit> Separate(Target target, ImageFilter.Separable separable)
        => Seq((Width: separable.Row.Length, Height: 1, Taps: separable.Row), (Width: 1, Height: separable.Column.Length, Taps: separable.Column))
            .Filter(static pass => pass.Taps is not [1d])
            .Map(pass => new ImageFilter.Correlation(pass.Width, pass.Height, [.. pass.Taps.Select(static tap => (float)tap)], separable.Border)) switch {
                [] => target.Scope.Copy(target.Source, target.Destination, target.Extent),
                [var only] => Correlate(target, only),
                [var across, var down, ..] => (
                    from row in target.Scope.Scratch(target.Extent, (int)target.Source.FeatureChannels)
                    from swept in Correlate(target with { Destination = row }, across)
                    from correlated in Correlate(target with { Source = row }, down)
                    select correlated).Bracket(),
            };

    private static Convolution Window(ImageFilter.Correlation kernel)
        => new() {
            width = (uint)kernel.Width, height = (uint)kernel.Height, origin_x = -(kernel.Width / 2), origin_y = -(kernel.Height / 2),
            across = kernel.Border.Code, down = kernel.Border.Code,
        };

    private static IO<Unit> Correlate(Target target, ImageFilter.Correlation kernel)
        => IO.lift(Fault.Unless(kernel.Width > 0 && kernel.Height > 0 && (long)kernel.Width * kernel.Height == kernel.Weights.Length,
                ImagingReason.Miscounted, (kernel.Width, kernel.Height, kernel.Weights.Length)))
            .Bind(_ => target.Scope.Dispatch(
                KernelRecord.Of(Window(kernel)).Called(ShaderFunction.ImagingCorrelation) with { Buffers = [KernelRecord.Rows(kernel.Weights.AsSpan())] },
                target.Destination, [target.Source]));

    internal static IO<Unit> Convolved(CommandScope scope, MPSImage spread, WrapMode border, MPSImage source, MPSImage destination)
        => from extent in source.Colored
           from taps in spread.Colored
           from convolved in scope.Record(nameof(Planners.imaging_convolution_plan), _ => new imaging_convolution {
               width = (uint)taps.Width, height = (uint)taps.Height, across = border.Code, down = border.Code, share = 1f, lanes = convolution_lanes.all,
           }, extent, ((uint)imaging_convolution_role.picture, destination),
               [((uint)imaging_convolution_role.scene, Some(source)), ((uint)imaging_convolution_role.spread, Some(spread))])
           select convolved;

    internal static IO<Unit> Scattered(
        CommandScope scope, (Picture.Generated Spread, PixelExtent Size, WrapMode Border) optical, MPSImage source, MPSImage destination)
        => (from spread in scope.Image(optical.Spread)
            from coarse in Resampling.Bilinear(scope, source, optical.Size)
            from blurred in scope.Scratch(optical.Size)
            from convolved in Convolved(scope, spread, optical.Border, coarse, blurred)
            from stats in scope.Scratch(Statistics.Bounds)
            from averaged in scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageStatisticsMeanAndVariance(device), spread, stats)
            from resolved in scope.Dispatch(new KernelRecord(ShaderFunction.SpreadResolve), destination, [source, coarse, blurred, spread, stats])
            select resolved).Bracket();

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
        => from runs in IO.lift(Runs(spans))
           from mask in spans.Within.Traverse(scope.Image).As()
           from share in spans.Weight.Traverse(scope.Image).As()
           from vectors in spans.Motion.Traverse(motion => scope.Image(motion.Vectors)).As()
           from stream in Remembers(spans) ? scope.Kept(typeof(SortOrder)).Map(Some) : IO.pure(Option<GraphicsStream>.None)
           from sorted in scope.Record(nameof(Planners.imaging_sort_plan), pins => new imaging_sort {
               spans = runs,
               motion = pins.Of(spans.Motion.Map(static motion => new ReadOnlyMemory<motion_field>([motion.Field])).IfNone(default(ReadOnlyMemory<motion_field>))),
               hold = spans.Hold.Map(static hold => (float)hold.Time.TotalSeconds).IfNone(0f), interval = spans.Hold.Map(static hold => (float)hold.Interval.TotalSeconds).IfNone(0f),
           }, extent, ((uint)imaging_sort_role.picture, destination), [
               ((uint)imaging_sort_role.scene, Some(source)), ((uint)imaging_sort_role.mask, mask), ((uint)imaging_sort_role.share, share), ((uint)imaging_sort_role.motion, vectors),
           ], stream)
           select sorted;

    private static Fin<Spans_parameters> Runs(SortOrder.Spans spans)
        => Read(spans.Measure).Map(read => new Spans_parameters {
            measure = read.Measure, stops = read.Stops.Flag, encoding = Stored(spans.Encoding), light = new Light_weights { rgb = spans.Encoding.Gamut.Luminance },
            low = spans.Low, high = spans.High, margin = spans.Margin, descending = spans.Descending.Flag, jitter = spans.Jitter, length = (uint)spans.Length,
            raggedness = spans.Raggedness, angle = (float)spans.Heading.Radians, share = spans.Share, seed = new metal_seed_parameters { seed = spans.Seed },
        });

    private static Fin<(imaging_measure Measure, bool Stops)> Read(MaskMeasure measure)
        => measure.Map<Option<(imaging_measure Measure, bool Stops)>>(
            coverage: (imaging_measure.coverage, false), value: (imaging_measure.red, false), level: (imaging_measure.light, false), coveringLevel: None,
            light: (imaging_measure.light, true), meanLight: (imaging_measure.power, true), peakLight: (imaging_measure.peak, true), channels: None,
            hue: (imaging_measure.hue, false), saturation: (imaging_measure.saturation, false), colorfulness: (imaging_measure.colorfulness, false),
            relativeColorfulness: (imaging_measure.relative_colorfulness, false), perceivedHue: (imaging_measure.perceived_hue, false),
            perceivedChroma: (imaging_measure.perceived_chroma, false), perceivedLightness: (imaging_measure.perceived_lightness, false),
            distance: (imaging_measure.distance, false), height: None, facing: None).ToFin(Fault.Of(ImagingReason.Unsupported, measure));

    private static shading_color_encoding Stored(ColorEncoding encoding)
        => new() {
            primaries = encoding.Gamut == Gamut.DisplayP3 ? shading_color_primaries.display_p3
                : encoding.Gamut == Gamut.Rec2020 ? shading_color_primaries.rec2020 : shading_color_primaries.rec709,
            transfer = encoding.Transfer is Transfer.Linear ? shading_color_transfer.linear : shading_color_transfer.srgb,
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
            linear: static state => Resampling.Bilinear(state.Target.Scope, state.Target.Source, state.Target.Destination),
            cubic: static state => Resampled(state.Target, Sampling.Cubic),
            lanczos: static state => state.Extent.Width < state.Target.Extent.Width || state.Extent.Height < state.Target.Extent.Height
                ? state.Target.Scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageLanczosScale(d), state.Target.Source, state.Target.Destination)
                : Resampled(state.Target, Sampling.Lanczos));

    private static IO<Unit> Resampled(Target target, Sampling sampling)
        => WarpMaps.Drawn(target.Scope, target.Source, target.Destination, new Warp { Sampler = new(sampling, WrapMode.Clamp, WrapMode.Clamp), Taps = 256 });

    // --- [KUWAHARA]

    private static IO<Unit> Sectors(Target target, ImageFilter.KuwaharaSectors sectors) {
        int levels = sectors.Radius.Coverage.IsSome ? 0 : Decimation(sectors.Radius.Magnitude / 2d, target.Extent.ShortSide, WrapMode.Clamp);
        return (from reduced in Reduced(target, levels, levels)
                let ratio = (float)reduced.Extent.ShortSide / target.Extent.ShortSide
                let radius = sectors.Radius with { Value = sectors.Radius.Value * ratio }
                from tensor in target.Scope.Scratch(reduced.Extent)
                from structure in target.Scope.Scratch(reduced.Extent)
                from multiplied in target.Scope.Dispatch(new KernelRecord(ShaderFunction.ImagingStructureTensor), tensor, [reduced.Image])
                let uniformity = sectors.Uniformity * ratio
                from smoothed in Blur(new Target(target.Scope, tensor, structure, reduced.Extent), uniformity, uniformity, WrapMode.Clamp)
                from side in IO.lift((sectors with { Radius = radius }).Taps)
                from paint in target.Scope.Scratch(reduced.Extent)
                from filtered in target.Scope.Dispatch(
                    KernelRecord.Of(bind => new Kuwahara_sectors_parameters {
                        radius = radius.Parameters(plane => bind(plane)), sharpness = sectors.Sharpness, eccentricity = sectors.Eccentricity,
                    }), paint, [reduced.Image, structure])
                from resolved in target.Dispatch(
                    KernelRecord.Of(new Brush_resolve_parameters {
                        finish = Finish(sectors.Finish), impasto = sectors.Impasto,
                        length = 2f * (float)sectors.Radius.Magnitude, bristle = float.Max(1f, (float)sectors.Radius.Magnitude / 4f),
                    }).Called(ShaderFunction.BrushResolve),
                    [target.Source, paint, structure])
                select resolved).Bracket();
    }

    private static Kuwahara_finish_parameters Finish(Option<KuwaharaFinish> finish)
        => finish.Map(static settings => new Kuwahara_finish_parameters {
            hold = settings.Hold, low = settings.Band.Low, high = settings.Band.High, relief = settings.Relief, pitch = settings.Pitch,
            weave = settings.Weave.Parameters() with { rotation = (float)double.Ieee754Remainder(settings.Weave.Rotation.Radians, double.Tau) },
        }).IfNone(default(Kuwahara_finish_parameters));

    // --- [EDGES]

    private static IO<Unit> Respond(Target target, EdgeOperator edge)
        => from first in IO.lift(edge.Kernels.Head.ToFin(Fault.Of(ImagingReason.NoSamples, edge.Key)))
           let weights = edge.Kernels.SelectMany(static kernel => kernel.Weights).ToArray()
           from bounded in IO.lift(Fault.Unless(weights.Length <= (int)InternalMetalTypes.convolution_tap_limit, ImagingReason.Range, (edge.Key, weights.Length)))
           from responded in target.Scope.Dispatch(
               KernelRecord.Of(new imaging_edge_filters {
                   window = Window(first), count = (uint)edge.Kernels.Count, strongest = edge.Strongest.Flag, gain = edge.Gain,
               }).Called(ShaderFunction.ImagingEdgeResponse) with { Buffers = [KernelRecord.Rows<float>(weights)] }, target.Destination, [target.Source])
           select responded;

    internal static IO<MPSImage> Structure(Target target, double smoothing, Seq<(Structure_source Kind, Picture Picture)> guides = default) {
        const float Faint = 0.01f;
        (int width, int height) = (target.Extent.Width, target.Extent.Height);
        int levels = 32 - BitOperations.LeadingZeroCount((uint)(int.Max(width, height) - 1));
        return from pictures in guides.MapM(guide => target.Scope.Image(guide.Picture).Map(picture => (guide.Kind, Picture: picture))).As()
               from structure in (pictures.IsEmpty ? Seq((Kind: Structure_source.picture, Picture: target.Source)) : pictures).Rev()
                   .FoldM(Option<MPSImage>.None, (under, guide) => Followed(under, guide)).As()
               select structure.IfNone(target.Source);

        IO<Option<MPSImage>> Followed(Option<MPSImage> under, (Structure_source Kind, MPSImage Picture) guide)
            => from tensor in target.Scratch
               from measured in target.Scope.Dispatch(
                   new KernelRecord(ShaderFunction.ImagingStructureTensor) with { Constants = [((int)MediaTypes.structure_constant_source, (uint)guide.Kind)] }, tensor, [Some(guide.Picture)])
               from gathered in toSeq(Range(1, levels)).FoldM(Seq((MPSImage)tensor), (held, level) => Leveled(ShaderFunction.ImagingStructureGather, level, [Some(held[level - 1])]).Map(held.Add)).As()
               from spread in toSeq(Range(0, levels + 1)).Rev().FoldM(Option<MPSImage>.None, (above, level) =>
                   Leveled(ShaderFunction.ImagingStructureSpread, level, [Some(gathered[level]), above, None, level == 0 ? under : None]).Map(Some)).As()
               select spread;

        IO<MPSImage> Leveled(ShaderFunction function, int level, Seq<Option<MPSImage>> read)
            => from size in IO.lift(PixelExtent.Validated((width + (1 << level) - 1) >> level, (height + (1 << level) - 1) >> level))
               from image in target.Scope.Scratch(size)
               from written in target.Scope.Dispatch(KernelRecord.Of(new Imaging_structure_level {
                   structure = new Imaging_structure { deviation = (float)smoothing, faint = Faint }, level = (uint)level, width = (uint)width, height = (uint)height,
               }).Called(function), image, read)
               select (MPSImage)image;
    }

    private static IO<Unit> Inked(Target target, ImageFilter.CoherentLines lines) {
        Coherent_lines settings = new() {
            ink = lines.Ink, paper = lines.Paper, light = new Light_weights { rgb = lines.Working.Luminance }, width = lines.Width, threshold = lines.Threshold, softness = lines.Softness, coherence = lines.Coherence, fill = lines.Fill,
        };
        return (from valid in IO.lift(Fault.Unless(
                    lines.Width is > 0f and < float.PositiveInfinity && float.IsFinite(lines.Threshold) && lines.Softness is >= 0f and < float.PositiveInfinity
                        && lines.Coherence is >= 0f and < float.PositiveInfinity && lines.Fill is >= 0f and <= 65504f, ImagingReason.Range, lines))
                from response in target.Scratch
                from structure in Structure(target, lines.Smoothing)
                from measured in target.Scope.Dispatch(
                    KernelRecord.Of(settings).Called(ShaderFunction.ImagingLineResponse), response, [target.Source, structure])
                from inked in target.Dispatch(KernelRecord.Of(settings).Called(ShaderFunction.ImagingCoherentLines), [target.Source, response])
                select inked).Bracket();
    }

    private static IO<Unit> Guide(Target target, ImageFilter.Guided guided) {
        bool colored = guided.Color > 0f;
        int reduction = guided.Downsample.IfNone(guided.Radius switch { >= 16 => 4, >= 8 => 2, _ => 1 });
        (int moments, int lines) = (guided.Scalar, colored) switch { (true, true) => (4, 1), (true, false) => (2, 1), (false, true) => (7, 4), (false, false) => (3, 2) };
        KernelRecord record = KernelRecord.Of(new Imaging_guided {
            guide = new Guide_measure { light = new Light_weights { rgb = guided.Working.Luminance }, color = guided.Color, black = guided.Black },
            tolerance = guided.Tolerance * guided.Tolerance, radius = (uint)((guided.Radius - 1) / int.Max(reduction, 1) + 1),
        });
        return (from valid in IO.lift(Fault.Unless(
                    guided.Radius > 0 && reduction > 0 && guided.Tolerance is > 0f and < float.PositiveInfinity && guided.Tolerance * guided.Tolerance > 0f
                        && guided.Color is >= 0f and < float.PositiveInfinity && guided.Black is >= 0f and < float.PositiveInfinity, ImagingReason.Range, guided))
                from guide in target.Scope.Image(guided.Guide)
                from weights in guided.Weights.Traverse(target.Read).As()
                from grid in IO.lift(PixelExtent.Validated((target.Extent.Width - 1) / reduction + 1, (target.Extent.Height - 1) / reduction + 1))
                from held in target.Scope.Scratch(grid, 4 * moments)
                from prepared in target.Scope.Dispatch(Kernel(ShaderFunction.ImagingGuidedMoments) with { Grid = KernelGrid.Threads(grid.Width, grid.Height) }, held, [Some(target.Source), Some(guide), weights])
                from across in Averaged(grid, held, moments, down: false)
                from fitted in Averaged(grid, across, lines, down: true, fits: true)
                from smoothed in Averaged(grid, fitted, lines, down: false)
                from finished in Averaged(grid, smoothed, lines, down: true)
                from restored in target.Dispatch(Kernel(ShaderFunction.ImagingGuided), [guide, finished])
                select restored).Bracket();

        IO<MPSTemporaryImage> Averaged(PixelExtent grid, MPSTemporaryImage prior, int written, bool down, bool fits = false)
            => target.Scope.Chain(grid, prior, (input, output) => target.Scope.Dispatch(
                Kernel(ShaderFunction.ImagingGuidedAverage, down, fits) with { Grid = KernelGrid.Threads(grid.Width, grid.Height) },
                output, [input]), channels: 4 * written);

        KernelRecord Kernel(ShaderFunction function, bool down = false, bool fits = false)
            => record.Called(function) with {
                Constants = [
                    ((int)imaging_guided_constant.scalar, guided.Scalar.Flag), ((int)imaging_guided_constant.colored, colored.Flag),
                    ((int)imaging_guided_constant.column, down.Flag), ((int)imaging_guided_constant.fitted, fits.Flag),
                ],
            };
    }
}
