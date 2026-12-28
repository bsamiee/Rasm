using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record LuminanceBand(float Low, float High, bool Centroid, bool Excess) {
    internal static LuminanceBand Key { get; } = new(0.85f, 1f, Centroid: false, Excess: false);
    internal static LuminanceBand Fill { get; } = new(0.35f, 0.6f, Centroid: false, Excess: false);
    internal static LuminanceBand Ambient { get; } = new(0f, 0.15f, Centroid: false, Excess: false);
    internal static LuminanceBand Bright { get; } = new(0.78f, 1f, Centroid: true, Excess: false);
    internal static LuminanceBand Dark { get; } = new(0f, 0.22f, Centroid: true, Excess: false);
    internal static LuminanceBand Upper { get; } = new(0.55f, 1f, Centroid: true, Excess: true);

    internal static ImmutableArray<LuminanceBand> Items { get; } = [Key, Fill, Ambient, Bright, Dark, Upper];
    internal static Seq<float> Ranks { get; } = (toSeq(Items).Bind(static band => Seq(band.Low, band.High)) + Seq(0.95f, 0.05f, 0.9f, 0.1f)).Distinct().Strict();
    internal static FrozenDictionary<float, int> Places { get; } = Ranks.Index().ToFrozenDictionary(static entry => entry.Item, static entry => entry.Index);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Statistics {
    internal static PixelExtent Texel { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();
    internal static PixelExtent Bounds { get; } = PixelExtent.Validated(2, 1).ThrowIfFail();

    private const int RegionCount = 8;

    private static readonly Rectangle s_texel = new(0, 0, 1, 1);
    private static readonly int s_steepest = RegionCount + LuminanceBand.Items.Length + 2;
    private static readonly ImageFilter s_across = new ImageFilter.Correlation(3, 1, [-0.5f, 0f, 0.5f], WrapMode.Clamp);
    private static readonly ImageFilter s_down = new ImageFilter.Correlation(1, 3, [0.5f, 0f, -0.5f], WrapMode.Clamp);

    // --- [EXTENT]

    private static PixelExtent Plot(Scope kind, PixelExtent source)
        => kind switch {
            Scope.Histogram histogram => Strip(histogram.Bins, 1),
            Scope.Waveform waveform => Strip(int.Min(waveform.Plot.Width, source.Width), waveform.Plot.Height),
            Scope.Grid grid => grid.Plot,
        };

    private static PixelExtent Strip(int width, int height) => PixelExtent.Validated(width, height).ThrowIfFail();

    internal static Sample_region Region(Rectangle region) => new() { left = region.Left, top = region.Top, right = region.Right, bottom = region.Bottom };

    internal static Sample_region Region(PixelExtent extent, Option<Rectangle> region = default) => Region(Rectangle.Intersect(region.IfNone(Whole(extent)), Whole(extent)));

    internal static Luminance_samples Luminance(Sample_region region, Option<Gamut> working, bool stored = false)
        => new() {
            weights = working.Map(static gamut => gamut.Luminance).IfNone(Vector3.Zero), region = region, floor = FrameStatistic.Floor,
            greatest = working.IsNone.Flag, stored = stored.Flag,
        };

    private static Rectangle Whole(PixelExtent extent) => new(0, 0, extent.Width, extent.Height);

    private static MTLRegion Clipped(Rectangle region) => MTLRegion.Create2D(region.X, region.Y, region.Width, region.Height);

    private static int Clusters(int size) => int.Max(size, 1);

    // --- [ENCODING]

    internal static Work Plan(Picture.Measured measured) {
        (Picture input, Measurement measurement) = Prepared(measured);
        bool stored = Stored(input);
        (Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>> size) = measurement switch {
            Measurement.Luminance luminance => At(Texel, target => Summarize(target, luminance.Statistic, luminance.Working, stored)),
            Measurement.Percentiles percentiles => At(Bounds,
                target => Rank(target, Luminance(Region(target.Extent), percentiles.Working, stored), [percentiles.Low, percentiles.High])),
            Measurement.Metering metering => At(Texel, target => Meter(target, metering.Meter, metering.Working, stored)),
            Measurement.Scope plot => (target => target.Destination.Colored.Bind(written => Scoped(target, plot.Kind, written, input.Content)),
                source => Plot(plot.Kind, source)),
            Measurement.ScopeCells cells => (target => ScopeCells(target, cells.Kind, Plot(cells.Kind, target.Extent), target.Destination), Fin.Succ),
            Measurement.Clipping clipping => At(Strip(3, 1), target => {
                Rectangle frame = Whole(target.Extent);
                return Tabulate(target, Seq((Level: clipping.Levels.Low, Above: false), (Level: clipping.Levels.High, Above: true),
                    (Level: float.NegativeInfinity, Above: true)).Map<Fin<(KernelDispatch, Rectangle)>>(limit => (
                        KernelPrograms.Kernel(new Clipping_samples { level = limit.Level, above = limit.Above.Flag, stored = true.Flag, tallied = true.Flag }), frame)));
            }),
            Measurement.Palette palette => At(Strip(Clusters(palette.Size), 2), target =>
                IO.lift(Fault.Unless(palette.Size > 0, ImagingReason.Range, palette.Size))
                    .Bind(_ => Cluster(target, Region(target.Extent, palette.Region), palette.Size))),
            Measurement.Lighting lighting => At(Strip(int.Max(s_steepest + 1 + LuminanceBand.Ranks.Count, Clusters(lighting.PaletteSize)), 3),
                target => Light(target, lighting, stored)),
            Measurement.Patches patches => At(Strip(patches.Placement.Chart.D50.Count, 1), target => Patches(target, patches.Placement)),
            Measurement.Reach reach => At(Bounds, target => Reach(target, reach, stored)),
            Measurement.ChromaticProfile profile => At(Strip(1 + profile.Bands.Count, 1), target => {
                Rectangle frame = Whole(target.Extent);
                Fin<(KernelDispatch, Rectangle)> chroma = (KernelPrograms.Kernel(new Color_samples { region = Region(frame), chroma = true.Flag }), frame);
                return Tabulate(target, chroma.Cons(profile.Bands.Map(band => Window(band.Region, target.Extent).Map(window => (KernelPrograms.Kernel(band.Weight switch {
                    ChromaticWeight.Uniform => new Chromatic_band { gain = 1f },
                    ChromaticWeight.Powered power => new() { gain = 1f, luminance_power = power.LumaPower, chroma_power = power.ChromaPower, offset = power.Floor },
                    ChromaticWeight.LinearLuma linear => new() { gain = linear.Slope, luminance_power = 1f, offset = linear.Offset },
                } with { luminance = profile.Working.Luminance, region = Region(window) }), window)))));
            }),
            Measurement.Tones tones => At(tones.Grid, target =>
                from ordered in IO.lift(Fault.Unless(tones.Low >= 0f && tones.Low <= tones.High && tones.High <= 1f, ImagingReason.Range, (tones.Low, tones.High)))
                let pixels = ((target.Extent.Width - 1) / tones.Grid.Width + 1) * ((target.Extent.Height - 1) / tones.Grid.Height + 1)
                from sampled in IO.lift(Fault.Unless(pixels <= (int)InternalMetalTypes.tile_tone_pixels, MetalReason.Oversize, pixels))
                from toned in target.Dispatch(Parameters.Of(new Tile_tones_parameters {
                    luminance = tones.Working.Luminance, columns = (uint)target.Destination.Width, rows = (uint)target.Destination.Height, low = tones.Low, high = tones.High,
                }).Called("tile_tones") with { Collective = Some(new ThreadgroupShape(new MTLSize(int.Min(pixels, (int)InternalMetalTypes.tile_tone_threads), 1, 1))), WorkUnits = pixels }, [target.Source])
                select toned),
            Measurement.Comparison comparison => (target =>
                target.Scope.Image(comparison.Reference).Bind(reference => target.Scope.Execute(new FrameDifference(target.Extent),
                    [target.Source, reference], [target.Destination])), source => PixelExtent.Validated(source.Width, source.Height + 1)),
            Measurement.Temperature temperature => At(Texel, target => Tabulate(target, [
                (KernelPrograms.Kernel(new Color_samples { region = Region(target.Extent, temperature.Region), stored = stored.Flag }), Whole(target.Extent)),
            ])),
        };
        return Work.Transform(input, (input.Content, measurement),
            (scope, _, source, destination) => source.Colored.Bind(extent => encode(new Target(scope, source, destination, extent))),
            (_, extent) => size(extent), cacheOutput: measurement is not Measurement.Scope { Kind: Scope.Histogram });

        static (Func<Target, IO<Unit>>, Func<PixelExtent, Fin<PixelExtent>>) At(PixelExtent extent, Func<Target, IO<Unit>> encode)
            => (encode, _ => extent);
    }

    private static (Picture Input, Measurement Measurement) Prepared(Picture.Measured measured)
        => (measured.Input, measured.Measurement) switch {
            (var input, Measurement.Reach reach) when Stored(input) != Stored(reach.Reference)
                => (Straight(input), reach with { Reference = Straight(reach.Reference) }),
            (var input, Measurement.Comparison comparison) => (Straight(input), comparison with { Reference = Straight(comparison.Reference) }),
            (var input, (Measurement.Tones or Measurement.Clipping or Measurement.Lighting) and var measurement)
                => (input.Content.Code() is metal_pixel_alpha.straight ? new Picture.Positional(input, new PositionalOperation.Premultiply()) : input, measurement),
            (var input, Measurement.Scope { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } color }) =>
                (Straight(new Picture.Point(input, color.Signal.Decode)), new Measurement.Scope(color with { Signal = color.Signal with { Transfer = new Transfer.Linear() } })),
            (var input, Measurement.ScopeCells { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } color }) =>
                (Straight(new Picture.Point(input, color.Signal.Decode)), new Measurement.ScopeCells(color with { Signal = color.Signal with { Transfer = new Transfer.Linear() } })),
            (var input, (Measurement.ChromaticProfile or Measurement.Palette or Measurement.Patches or Measurement.ScopeCells
                or Measurement.Scope { Kind: not Scope.Histogram }) and var measurement)
                => (Straight(input), measurement),
            var original => original,
        };

    private static bool Stored(Picture input) => input.Content.Code() is metal_pixel_alpha.premultiplied;

    private static Picture Straight(Picture input) => Stored(input) ? new Picture.Positional(input, new PositionalOperation.Unpremultiply()) : input;

    // --- [REDUCTIONS]

    internal static IO<MPSImage> Extrema(CommandScope scope, MPSImage image)
        => from pair in scope.Scratch(Bounds, (int)image.FeatureChannels)
           from bounded in scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageStatisticsMinAndMax(device), image, pair)
           select (MPSImage)pair;

    private static IO<MPSImage> Totaled(CommandScope scope, MPSImage values, Rectangle region)
        => region is { Width: > 0, Height: > 0 }
            ? from total in scope.Scratch(Texel)
              from reduced in (from rows in IO.lift(PixelExtent.Validated(Texel.Width, region.Height))
                               from column in scope.Scratch(rows)
                               from row in use(() => new MPSImageReduceRowSum(scope.Renderer.Device) { EdgeMode = MPSImageEdgeMode.Zero, ClipRectSource = Clipped(region) })
                               from across in scope.Encode(row, values, column)
                               from stack in use(() => new MPSImageReduceColumnSum(scope.Renderer.Device) {
                                   EdgeMode = MPSImageEdgeMode.Zero,
                                   ClipRectSource = Clipped(Whole(rows)),
                               })
                               from down in scope.Encode(stack, column, total)
                               select down).Bracket()
              select (MPSImage)total
            : IO.lift(PixelTable.Row([Vector4.Zero])).Bind(scope.Table);

    private static IO<Unit> Tabulate(Target target, Seq<Fin<(KernelDispatch Dispatch, Rectangle Region)>> samples)
        => (from values in target.Scratch
            from totals in samples.MapM(sample => IO.lift(sample).Bind(entry =>
                target.Scope.Dispatch(entry.Dispatch, values, [target.Source]).Bind(_ => Totaled(target.Scope, values, entry.Region))))
            from written in target.Scope.Copy(target.Destination, Tabled(totals))
            select written).Bracket();

    private static Seq<(MPSImage Source, Rectangle Region, Point Place)> Tabled(Seq<MPSImage> totals) => totals.Map(static (total, index) => (total, s_texel, new Point(index, 0))).Strict();

    private static IO<Unit> Reduced<T>(Target target, T samples, Reduction reduction = Reduction.mean) where T : unmanaged
        => (from values in target.Scratch
            from sampled in target.Scope.Dispatch(samples, values, [target.Source])
            from summary in reduction is Reduction.mean
                ? Totaled(target.Scope, values, Whole(target.Extent))
                : Extrema(target.Scope, values)
            from written in target.Scope.Dispatch(new Reduced_value { reduced = reduction }, target.Destination, [summary])
            select written).Bracket();

    // --- [DIFFERENCE]

    private static Fin<Rectangle> Window(UnitRect area, PixelExtent extent) => Metering.Validated(0f, 1f, 0f, area.Low.Vector, area.High.Vector).Map(meter => meter.Window(extent));

    private static IO<Unit> Reach(Target target, Measurement.Reach reach, bool stored) {
        PixelExtent analysis = reach.Analysis.Map(target.Extent.Fitted).IfNone(target.Extent);
        int width = int.Max(1, int.CreateSaturating(double.Round(reach.Window.Pixels(analysis), MidpointRounding.ToEven)));
        return (
            from reference in target.Scope.Image(reach.Reference)
            from extent in reference.Colored
            from matched in IO.lift(Fault.Unless(extent == target.Extent, MetalReason.Mismatch, (extent, target.Extent)))
            from area in IO.lift(reach.Interior.Match(Some: region => Window(region, analysis), None: () => Whole(analysis)))
            from covered in IO.lift(Fault.Unless(area is { Width: > 0, Height: > 0 }, ImagingReason.NoSamples, area))
            from bounded in IO.lift(Fault.Unless(width <= TexturePool.MaximumExtent, MetalReason.Oversize, width))
            from values in target.Scratch
            from sampled in target.Scope.Dispatch(Parameters.Of(new Color_samples { region = Region(extent), stored = stored.Flag }).Called("difference_samples"), values, [target.Source, reference])
            from quantile in target.Scope.Scratch(Texel)
            from ranked in Sorting.Ranked(target.Scope, [reach.Quantile], extent, values, quantile)
            from total in Totaled(target.Scope, values, Whole(extent))
            from scaled in analysis == extent ? IO.pure(values) :
                target.Scope.Scratch(analysis).Bind(image => Filtering.Encode(target.Scope, new ImageFilter.Scale(analysis, Sampling.Linear), values, image).Map(_ => image))
            from boxed in width is 1 ? IO.pure(scaled) :
                target.Scope.Scratch(analysis).Bind(image => Filtering.Encode(target.Scope, new ImageFilter.Box(width, width), scaled, image).Map(_ => image))
            from found in target.Scope.Execute(new ReachHotspot(analysis, area), [boxed, total, quantile], [target.Destination])
            select found).Bracket();
    }

    // --- [LEVELS]

    private static IO<Unit> Summarize(Target target, FrameStatistic statistic, Gamut working, bool stored) {
        Luminance_samples samples = Luminance(Region(target.Extent), working, stored) with { logarithmic = statistic.Logarithmic.Flag };
        return statistic.Quantile.Match(
            Some: rank => rank switch {
                0f => Reduced(target, samples with { uncovered = float.PositiveInfinity }, Reduction.minimum),
                1f => Reduced(target, samples with { uncovered = float.NegativeInfinity }, Reduction.maximum),
                _ => Rank(target, samples, [rank]),
            },
            None: () => statistic.PerChannel ? Reduced(target, new Color_samples { region = samples.region, stored = samples.stored }) : Reduced(target, samples));
    }

    private static IO<Unit> Rank(Target target, Luminance_samples samples, Seq<float> ranks)
        => (from levels in target.Scratch
            from sampled in target.Scope.Dispatch(samples, levels, [target.Source])
            from ranked in Sorting.Ranked(target.Scope, ranks, target.Extent, levels, target.Destination)
            select ranked).Bracket();

    private static IO<Unit> Meter(Target target, Metering meter, Gamut working, bool stored)
        => meter.Window(target.Extent) switch {
            { Width: > 0, Height: > 0 } window => (
                from levels in target.Scratch
                from bounds in target.Scope.Scratch(Bounds)
                from weighted in target.Scratch
                from sampled in target.Scope.Dispatch(Luminance(Region(window), working, stored), levels, [target.Source])
                from ranked in Sorting.Ranked(target.Scope, [meter.Low, meter.High], target.Extent, levels, bounds)
                from metered in target.Scope.Dispatch(
                    new Metering_samples {
                        center = Region(Rectangle.Inflate(window, -window.Width / 4, -window.Height / 4)),
                        border = 1f - meter.Center, floor = FrameStatistic.Floor,
                    },
                    weighted, [levels, bounds])
                from total in Totaled(target.Scope, weighted, window)
                from written in target.Scope.Dispatch(new Reduced_value { reduced = Reduction.mean }, target.Destination, [total])
                select written).Bracket(),
            var empty => IO.fail<Unit>(Fault.Of(ImagingReason.NoSamples, empty)),
        };

    // --- [SCOPES]

    private static IO<Unit> Scoped(Target target, Scope kind, PixelExtent plot, PixelContent content)
        => kind switch {
            Scope.Histogram histogram => Binned(target, histogram, content),
            Scope.Grid grid => (from cells in target.Scratch
                                from placed in ScopeCells(target, grid, plot, cells)
                                from counted in target.Scope.Execute(new CellCounts(target.Extent, plot, grid.Planes), [cells], [target.Destination])
                                select counted).Bracket(),
        };

    private static IO<Unit> ScopeCells(Target target, Scope.Grid grid, PixelExtent plot, MPSImage cells) {
        KernelDispatch placement = grid switch {
            Scope.Waveform waveform => Parameters.Of(new Waveform_parameters { width = plot.Width, height = plot.Height, luminance = waveform.Working.Luminance }).Called(waveform),
            Scope.Vectorscope vectorscope => Plane(vectorscope.ToYpbpr * new Matrix4x4(
                0f, 0f, 0f, 0f, vectorscope.Magnification, 0f, 0f, 0f, 0f, vectorscope.Magnification, 0f, 0f, 0.5f, 0.5f, 0f, 1f)),
            Scope.Chromaticity chromaticity => Plane(chromaticity.Signal.Gamut.ToXyz * new Matrix4x4(1f, 0f, 0f, 1f, 0f, 1f, 0f, 1f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f)),
        };
        return IO.lift(Fault.Unless((long)plot.Width * plot.Height < 1 << 24, MetalReason.Oversize, (plot.Width, plot.Height)))
            .Bind(_ => target.Scope.Dispatch(placement, cells, [target.Source]));

        KernelDispatch Plane(Matrix4x4 place) => KernelPrograms.Kernel(new Plane_scope { width = plot.Width, height = plot.Height, to_plane = place });
    }

    private static IO<Unit> Binned(Target target, Scope.Histogram histogram, PixelContent content) {
        Histogram_accumulate scale = histogram switch {
            Scope.Histogram.Highlights highlights => new() { bins_per_stop = highlights.BinsPerStop, floor = 1f, reference = 1f, linear_span = 1f },
            Scope.Histogram.Exposure exposure => new() {
                bins_per_stop = exposure.Bins / (exposure.Stops.High - exposure.Stops.Low), floor = exposure.LowerBound(0),
                reference = Metering.MiddleGray, origin = exposure.Stops.Low,
            },
        };
        return (
            from counts in target.Scope.Stream.Histogram(target.Destination, histogram)
            from cleared in target.Scope.Stream.Blit(blit => blit.FillBuffer(counts, new NSRange(0, (nint)counts.Length), 0))
            let parameters = scale with {
                luminance = histogram.Working.Luminance,
                bins = (uint)histogram.Bins,
                alpha = content.Code(),
            }
            from accumulated in target.Scope.Dispatch(KernelPrograms.Kernel(parameters), target.Source, [], inputBuffer: Some(counts))
            from written in target.Scope.Dispatch(Parameters.NoArguments.Called("histogram_counts"), target.Destination, [], inputBuffer: Some(counts))
            select written).Bracket();
    }

    // --- [LIGHTING]

    private static IO<Unit> Cluster(Target target, Sample_region region, int count)
        => (from clustered in CoreImageRendering.ClusterMeans(target.Scope, target.Source, target.Extent, region, count, stored: false)
            from labels in target.Scope.Scratch(clustered.Extent)
            from labelled in target.Scope.Dispatch("palette_labels", labels, [clustered.Colors, clustered.Means], count)
            from gathered in target.Scope.Execute(new ClusterMoments(clustered.Extent, count), [clustered.Colors, labels], [target.Destination])
            select gathered).Bracket();

    private static IO<Unit> Light(Target target, Measurement.Lighting lighting, bool stored) {
        PixelExtent bound = target.Extent.Fitted(lighting.Analysis);
        Rectangle frame = Whole(bound);
        Rectangle subject = Inset(0.12f);
        Seq<Rectangle> areas = [
            frame, subject, Inset(0.25f), Inset(0.18f),
            Rectangle.Intersect(Rectangle.FromLTRB((frame.Width + 1) / 2, 0, frame.Width, frame.Height), subject),
            Rectangle.Intersect(Rectangle.FromLTRB(0, 0, frame.Width / 2, frame.Height), subject),
            Rectangle.Intersect(Rectangle.FromLTRB(0, 0, frame.Width, frame.Height / 2), subject),
            Rectangle.Intersect(Rectangle.FromLTRB(0, (frame.Height + 1) / 2, frame.Width, frame.Height), subject),
        ];
        int clusters = Clusters(lighting.PaletteSize);
        return (
            from sized in IO.lift(Fault.Unless(lighting.PaletteSize > 0, ImagingReason.Range, lighting.PaletteSize))
            from sample in target.Scope.Scratch(bound)
            from levels in target.Scope.Scratch(bound)
            from across in target.Scope.Scratch(bound)
            from down in target.Scope.Scratch(bound)
            from values in target.Scope.Scratch(bound)
            from ranks in target.Scope.Scratch(Strip(LuminanceBand.Ranks.Count, 1))
            from steepest in target.Scope.Scratch(Bounds)
            from palette in target.Scope.Scratch(Strip(clusters, 2))
            let whole = new Target(target.Scope, sample, ranks, bound)
            from prepared in Resampling.Bilinear(target.Scope, target.Source, bound)
                .Bind(scaled => target.Scope.Dispatch(new Color_samples { region = Region(bound), stored = stored.Flag }, sample, [scaled])).Bracket()
            from leveled in target.Scope.Dispatch(new Lighting_levels { weights = lighting.Working.Luminance, floor = FrameStatistic.Floor }, levels, [sample])
            from horizontal in Filtering.Encode(target.Scope, s_across, levels, across)
            from vertical in Filtering.Encode(target.Scope, s_down, levels, down)
            from turned in target.Scope.Dispatch(new Lighting_gradients(), values, [levels, across, down])
            from momentsTotal in Totaled(target.Scope, values, subject)
            from sloped in target.Scope.Dispatch(new Lighting_gradients { steepest = true.Flag }, values, [levels, across, down])
            from bounds in use(() => new MPSImageStatisticsMinAndMax(target.Scope.Renderer.Device) { EdgeMode = MPSImageEdgeMode.Zero, ClipRectSource = Clipped(subject) })
            from extreme in target.Scope.Encode(bounds, values, steepest)
            from ranked in Rank(whole, Luminance(Region(subject), lighting.Working), LuminanceBand.Ranks)
            from areaTotals in areas.MapM(region => Totaled(target.Scope, levels, region))
            from bandTotals in LuminanceBand.Items.MapM(band =>
                target.Scope.Dispatch(
                    new Lighting_band {
                        floor = FrameStatistic.Floor, low = LuminanceBand.Places[band.Low], high = LuminanceBand.Places[band.High], centroid = band.Centroid.Flag, excess = band.Excess.Flag,
                    },
                    values, [sample, levels, ranks])
                    .Bind(_ => Totaled(target.Scope, values, subject)))
            from logged in target.Scope.Dispatch(Luminance(Region(subject), lighting.Working) with { logarithmic = true.Flag }, values, [sample])
            from logTotal in Totaled(target.Scope, values, subject)
            from clustered in Cluster(whole with { Destination = palette }, Region(subject), clusters)
            from placed in target.Scope.Copy(target.Destination, [
                .. Tabled(momentsTotal.Cons(areaTotals + bandTotals).Add(logTotal)), (steepest, new Rectangle(1, 0, 1, 1), new Point(s_steepest, 0)),
                (ranks, new Rectangle(0, 0, LuminanceBand.Ranks.Count, 1), new Point(s_steepest + 1, 0)), (palette, new Rectangle(0, 0, clusters, 2), new Point(0, 1)),
            ])
            select placed).Bracket();

        Rectangle Inset(float share) => Metering.Validated(0f, 1f, 0f, new Vector2(share), new Vector2(1f - share)).ThrowIfFail().Window(bound);
    }

    // --- [CHARTS]

    private static IO<Unit> Patches(Target target, ChartPlacement placement) {
        FrameQuad quad = placement.Quad;
        ColorChart chart = placement.Chart;
        Vector2 sides = new(
            (Vector2.Distance(quad.TopLeft, quad.TopRight) + Vector2.Distance(quad.BottomLeft, quad.BottomRight)) / 2f,
            (Vector2.Distance(quad.TopLeft, quad.BottomLeft) + Vector2.Distance(quad.TopRight, quad.BottomRight)) / 2f);
        return
            from finite in IO.lift(Fault.Unless(sides.X is > 0f and < float.PositiveInfinity && sides.Y is > 0f and < float.PositiveInfinity, ImagingReason.Range, sides))
            let taps = Vector2.Max(Vector2.One, Vector2.Round(placement.Footprint * sides / new Vector2(chart.Columns, chart.Rows), MidpointRounding.ToEven))
            from sized in IO.lift(Fault.Unless((double)taps.X <= int.MaxValue && (double)taps.Y <= int.MaxValue, MetalReason.Oversize, taps))
            let parameters = new Chart_patches { homography = quad.Homography, columns = chart.Columns, taps_across = (int)taps.X, taps_down = (int)taps.Y, sides = sides }
            let dispatch = KernelPrograms.Kernel(parameters, long.Min(parameters.taps_across, InternalMetalTypes.chart_patch_taps) * long.Min(parameters.taps_down, InternalMetalTypes.chart_patch_taps))
            from sampled in placement switch {
                ChartPlacement.Flat => target.Dispatch(dispatch, [target.Source]),
                ChartPlacement.LatLong latLong => Viewed(target, latLong, dispatch),
            }
            select sampled;
    }

    private static IO<Unit> Viewed(Target target, ChartPlacement.LatLong latLong, KernelDispatch dispatch) {
        Projection.Equirectangular panorama = new(target.Extent);
        return (
            from view in target.Scope.Scratch(latLong.Lens.Extent)
            from warp in IO.lift(WarpMaps.Encode(new Picture.Warped(
                new Picture.Frame(),
                [new WarpSample(new CoordinateMap.Reprojection(latLong.Lens, panorama, latLong.View.Rotation, new(Sampling.Nearest, panorama.Wrap.Across, panorama.Wrap.Down)), Vector4.One)])))
            from warped in target.Scope.Dispatch(warp, view, [target.Source])
            from sampled in target.Dispatch(dispatch, [view])
            select sampled).Bracket();
    }

    // --- [READ_BACKS]

    internal static unsafe MeasuredValue.Histogram Histogram(IMTLBuffer source, Scope.Histogram histogram) {
        uint[] counts = new ReadOnlySpan<uint>((void*)source.Contents, histogram.Bins * histogram.Planes).ToArray();
        return new(toSeq(Range(0, histogram.Planes)).Map(plane => (ReadOnlyMemory<uint>)counts.AsMemory(plane * histogram.Bins, histogram.Bins)).Strict());
    }

    internal static Fin<MeasuredValue> Read(Measurement measurement, ReadOnlyMemory2D<Vector4> texels)
        => measurement switch {
            Measurement.Luminance luminance => Counted(texels.Span[0, 0], luminance.Statistic).Map(static MeasuredValue (texel) => new MeasuredValue.Statistic(texel)),
            Measurement.Percentiles percentiles => Counted(texels.Span[0, 0], (percentiles.Low, percentiles.High))
                .Map(MeasuredValue (low) => new MeasuredValue.Levels(low.X, texels.Span[0, 1].X)),
            Measurement.Metering metering => Counted(texels.Span[0, 0], metering.Meter).Map(static MeasuredValue (texel) =>
                new MeasuredValue.Stops((float)(double.Log2(Metering.MiddleGray) - texel.X))),
            Measurement.Scope scope => Planes(texels, scope.Kind.Planes).Map(static MeasuredValue (planes) => new MeasuredValue.Counts(planes)),
            Measurement.ScopeCells cells => PixelExtent.Validated(texels.Width, texels.Height)
                .Map(MeasuredValue (source) => new MeasuredValue.ScopeCells(Plot(cells.Kind, source), texels)),
            Measurement.Clipping => Clipping(texels.Span[0, 0], texels.Span[0, 1], texels.Span[0, 2].W),
            Measurement.Palette palette => PaletteEntry.Merge(Entries(texels, 0), palette.Working) switch {
                { IsEmpty: true } => Fault.Of(ImagingReason.NoSamples, (palette.Size, palette.Region)),
                var entries => new MeasuredValue.Palette(entries),
            },
            Measurement.Lighting lighting => Lit(texels, lighting.Working, Clusters(lighting.PaletteSize)),
            Measurement.Patches patches => toSeq(texels.Span.GetRowSpan(0).ToArray())
                .Map((texel, patch) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, patches.Placement.Chart.D50.Count, patch).Map(_ => texel.AsVector3()))
                .Traverse(identity).As()
                .Bind(colors => ChartSamples.Validated(patches.Placement.Chart, patches.Working, colors))
                .Map(static MeasuredValue (samples) => new MeasuredValue.Patches(samples)),
            Measurement.Reach reach => Counted(texels.Span[0, 0], reach).Map(MeasuredValue (hotspot) => {
                Vector4 statistics = texels.Span[0, 1];
                UnitPoint place = hotspot.Z > 0f ? new UnitPoint(Fraction.Clamped(hotspot.X), Fraction.Clamped(hotspot.Y)) : UnitPoint.Center;
                return new MeasuredValue.Reach(place, statistics.X, hotspot.Z, statistics.Y);
            }),
            Measurement.ChromaticProfile profile => Counted(texels.Span[0, 0], profile).Map(MeasuredValue (total) =>
                new MeasuredValue.ChromaticProfile(total.X / total.W, profile.Bands.Map((_, index) => Centered(texels.Span[0, index + 1]).AsVector3()).Strict())),
            Measurement.Tones tones => texels.TryGetMemory(out ReadOnlyMemory<Vector4> pixels)
                ? new MeasuredValue.Tones(new ToneField.Grid(default, tones.Grid.Width, tones.Grid.Height,
                    Enumerable.Range(0, pixels.Length).Select(index => pixels.Span[index]).Select(static cell => cell.W > 0f ? LuminanceRange.Of(cell.X, cell.Y) : None).ToArray()))
                : Fault.Of(ImagingReason.Unsupported, tones.Grid),
            Measurement.Comparison comparison => PixelExtent.Validated(texels.Width, texels.Height - 1).Bind(extent =>
                Counted(texels.Span[extent.Height, 0], comparison).Map(MeasuredValue (totals) =>
                    new MeasuredValue.Comparison(
                        10d * double.Log10(3d * totals.W / totals.X),
                        totals.Y > 0f ? Some(double.Sqrt(totals.X / (double)totals.Y)) : None,
                        new PixelFrame(Point.Empty, extent, extent, new PixelContent.Values(),
                            block => texels.Span[..extent.Height, ..].CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))))),
            Measurement.Temperature temperature => Counted(texels.Span[0, 0], temperature.Region).Bind(texel =>
                temperature.Working.Temperature(texel.AsVector3() / texel.W)).Map(static MeasuredValue (value) => new MeasuredValue.Cct(value)),
        };

    private static Fin<Vector4> Counted(Vector4 texel, object subject) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, subject).Map(_ => texel);

    private static MeasuredValue.Clipped Clipping(Vector4 below, Vector4 above, float eligible) {
        static int Count(float value) => int.CreateSaturating(float.Round(value, MidpointRounding.ToEven));
        return new MeasuredValue.Clipped([Count(below.X), Count(below.Y), Count(below.Z)], [Count(above.X), Count(above.Y), Count(above.Z)]) {
            Eligible = Count(eligible), BelowAny = Count(below.W), AboveAny = Count(above.W),
        };
    }

    private static Fin<Seq<ReadOnlyMemory2D<float>>> Planes(ReadOnlyMemory2D<Vector4> texels, int planes) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(planes * texels.Height * texels.Width));
        return texels.TryGetMemory(out ReadOnlyMemory<Vector4> flat)
            ? toSeq(Range(0, planes)).Map(plane => {
                MemoryMarshal.Cast<Vector4, float>(flat.Span).AsSpan2D(flat.Length, 4).GetColumn(plane).CopyTo(samples.AsSpan(plane * flat.Length, flat.Length));
                return new ReadOnlyMemory2D<float>(samples, plane * flat.Length, texels.Height, texels.Width, 0);
            }).Strict()
            : Fault.Of(ImagingReason.Unsupported, (texels.Height, texels.Width));
    }

    private static Seq<PaletteEntry> Entries(ReadOnlyMemory2D<Vector4> texels, int top)
        => toSeq(Range(0, texels.Width)).Map(at => new PaletteEntry(texels.Span[top, at].AsVector3(), texels.Span[top + 1,
            at].AsVector2(), texels.Span[top, at].W)).Filter(static entry => entry.Share > 0f);

    private static Fin<MeasuredValue> Lit(ReadOnlyMemory2D<Vector4> texels, Gamut working, int clusters)
        => Counted(texels.Span[0, s_steepest + 1], working).Map(MeasuredValue (_) => {
            ReadOnlySpan<Vector4> sums = texels.Span.GetRowSpan(0)[..s_steepest];
            ReadOnlySpan<Vector4> regions = sums.Slice(1, RegionCount);
            Func<float, float> level = rank => float.Max(texels.Span[0, s_steepest + 1 + LuminanceBand.Places[rank]].X, FrameStatistic.Floor);
            Func<Vector3, float> luma = color => float.Max(Vector3.Dot(working.Luminance, color), FrameStatistic.Floor);
            Vector2 asymmetry = Saturated(new Vector2(Asymmetry(regions[4], regions[5]), Asymmetry(regions[6], regions[7])));
            Vector2 turn = sums[0].Z > 0f ? sums[0].AsVector2() / sums[0].Z : Vector2.Zero;
            Vector2 direction = 0.42f * asymmetry + 0.28f * Saturated(1.25f * (Band(LuminanceBand.Bright) - Band(LuminanceBand.Dark)).AsVector2())
                + 0.18f * Saturated(Band(LuminanceBand.Upper).AsVector2()) + 0.12f * turn;
            (Vector3 key, Vector3 fill) = (Band(LuminanceBand.Key).AsVector3(), Band(LuminanceBand.Fill).AsVector3());
            (double overall, double subject) = (Mean(regions[0]).IfNone(0d), Mean(regions[1]).IfNone(0d));
            (Option<double> center, Option<double> rim) = (Mean(regions[2]), Mean(regions[0] - regions[2]));
            bool backlit =
                (from inside in center from border in rim select border > inside * 1.35d && inside <= overall * 1.08d).Exists(identity)
                || Mean(regions[1] - regions[3]).Exists(edge => edge > subject * 1.25d && subject < overall * 1.05d);
            (float range, float steepest) = (float.Log2(level(0.95f)) - float.Log2(level(0.05f)), texels.Span[0, s_steepest].X);
            float scale = steepest + (level(0.9f) - level(0.1f));
            return new MeasuredValue.Lighting(
                key, fill, Band(LuminanceBand.Ambient).AsVector3(), float.Log2(luma(key)) - float.Log2(luma(fill)), range,
                (float)(double.Log2(Metering.MiddleGray) - Mean(sums[^1]).IfNone(0d)), (float)overall,
                direction, scale > 0f ? steepest / scale : 0f, asymmetry.Length() * float.Min(1f, range / float.Log2(6f)), backlit,
                PaletteEntry.Merge(Entries(texels.Slice(0, 0, texels.Height, clusters), 1), working));

            Vector4 Band(LuminanceBand band) => Centered(texels.Span[0, 1 + RegionCount + LuminanceBand.Items.IndexOf(band)]);
        });

    private static Vector4 Centered(Vector4 sums) => sums.W > 0f ? sums / sums.W : Vector4.Zero;

    private static Option<double> Mean(Vector4 sums) => sums.W > 0f ? (double)sums.X / sums.W : None;

    private static float Asymmetry(Vector4 positive, Vector4 negative) => (from above in Mean(positive) from below in Mean(negative) select (float)((above - below) / (above + below))).IfNone(0f);

    private static Vector2 Saturated(Vector2 cue) => cue * float.Min(1f, 1f / cue.Length());
}
