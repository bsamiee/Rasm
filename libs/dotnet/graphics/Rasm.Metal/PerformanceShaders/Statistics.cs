using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal.Encoding;
using Rasm.Metal.Graph;

namespace Rasm.Metal.PerformanceShaders;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct PaletteLabels;

internal readonly record struct HistogramCounts;

internal sealed record LuminanceBand(float Low, float High, bool Placed, bool Lifted) {
    internal static LuminanceBand Key { get; } = new(0.85f, 1f, Placed: false, Lifted: false);
    internal static LuminanceBand Fill { get; } = new(0.35f, 0.6f, Placed: false, Lifted: false);
    internal static LuminanceBand Ambient { get; } = new(0f, 0.15f, Placed: false, Lifted: false);
    internal static LuminanceBand Bright { get; } = new(0.78f, 1f, Placed: true, Lifted: false);
    internal static LuminanceBand Dark { get; } = new(0f, 0.22f, Placed: true, Lifted: false);
    internal static LuminanceBand Upper { get; } = new(0.55f, 1f, Placed: true, Lifted: true);

    internal static Seq<LuminanceBand> Items { get; } = [Key, Fill, Ambient, Bright, Dark, Upper];
    internal static Seq<float> Ranks { get; } = (Items.Bind(static band => Seq(band.Low, band.High)) + Seq(0.95f, 0.05f, 0.9f, 0.1f)).Distinct().Strict();
    internal static FrozenDictionary<float, int> Places { get; } = Ranks.Index().ToFrozenDictionary(static entry => entry.Item, static entry => entry.Index);

    internal LightingBand Terms => new() { Floor = FrameStatistic.Floor, Low = Places[Low], High = Places[High], Placed = Placed.Flag, Lifted = Lifted.Flag };
}

internal sealed record LightingRegions(Rectangle Frame, Rectangle Subject, Rectangle Center, Rectangle Rim) {
    internal static LightingRegions Of(PixelExtent extent) => new(Inset(extent, 0f), Inset(extent, 0.12f), Inset(extent, 0.25f), Inset(extent, 0.18f));

    internal Seq<Rectangle> Items => [
        Frame, Subject, Center, Rim,
        Rectangle.Intersect(Rectangle.FromLTRB((Frame.Width + 1) / 2, 0, Frame.Width, Frame.Height), Subject),
        Rectangle.Intersect(Rectangle.FromLTRB(0, 0, Frame.Width / 2, Frame.Height), Subject),
        Rectangle.Intersect(Rectangle.FromLTRB(0, 0, Frame.Width, Frame.Height / 2), Subject),
        Rectangle.Intersect(Rectangle.FromLTRB(0, (Frame.Height + 1) / 2, Frame.Width, Frame.Height), Subject),
    ];

    private static Rectangle Inset(PixelExtent extent, float share) => Metering.Validated(0f, 1f, 0f, new Vector2(share), new Vector2(1f - share)).ThrowIfFail().Window(extent);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Statistics {
    internal static PixelExtent Texel { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();
    internal static PixelExtent Bounds { get; } = PixelExtent.Validated(2, 1).ThrowIfFail();

    private const int MaximumCells = 1 << 24;
    private const int ExactBins = 1 << 15;
    private const int RegionCount = 8;

    private static readonly int Steepest = RegionCount + LuminanceBand.Items.Count + 2;
    private static readonly ImageFilter Across = new ImageFilter.Convolution(3, 1, [-0.5f, 0f, 0.5f], WrapMode.Clamp);
    private static readonly ImageFilter Down = new ImageFilter.Convolution(1, 3, [0.5f, 0f, -0.5f], WrapMode.Clamp);

    // --- [EXTENT]

    internal static PixelExtent Extent(Measurement measurement, PixelExtent source) =>
        measurement.Switch<PixelExtent, PixelExtent>(source,
            luminance: static (_, _) => Texel,
            percentiles: static (_, _) => Bounds,
            metering: static (_, _) => Texel,
            scope: static (extent, scope) => Plot(scope.Kind, extent),
            clipping: static (_, _) => Bounds,
            palette: static (_, palette) => Strip(Clusters(palette.Size), 2),
            lighting: static (_, lighting) => Strip(int.Max(Steepest + 1 + LuminanceBand.Ranks.Count, Clusters(lighting.PaletteSize)), 3),
            patches: static (_, patches) => Strip(patches.Placement.Chart.D50.Count, 1),
            comparison: static (extent, _) => Strip(extent.Width, extent.Height + 1),
            temperature: static (_, _) => Texel);

    private static PixelExtent Plot(Scope kind, PixelExtent source) =>
        kind.Switch<PixelExtent, PixelExtent>(source,
            histogram: static (_, histogram) => Strip(histogram.Bins, 1),
            waveform: static (extent, waveform) => Strip(int.Min(waveform.Plot.Width, extent.Width), waveform.Plot.Height),
            vectorscope: static (_, vectorscope) => vectorscope.Plot,
            chromaticity: static (_, chromaticity) => chromaticity.Plot);

    private static PixelExtent Strip(int width, int height) => PixelExtent.Validated(width, height).ThrowIfFail();

    internal static SampleRegion Region(Rectangle region) => new() { Left = region.Left, Top = region.Top, Right = region.Right, Bottom = region.Bottom };

    internal static SampleRegion Region(PixelExtent extent, Option<Rectangle> region = default) => Region(Rectangle.Intersect(region.IfNone(Whole(extent)), Whole(extent)));

    internal static LuminanceSamples Luminance(SampleRegion region, Option<Gamut> working) =>
        new() { Weights = working.Map(static gamut => gamut.Luminance).IfNone(Vector3.Zero), Region = region, Floor = FrameStatistic.Floor, Greatest = working.IsNone.Flag };

    private static Rectangle Whole(PixelExtent extent) => new(0, 0, extent.Width, extent.Height);

    private static MTLRegion Clipped(Rectangle region) => MTLRegion.Create2D(region.X, region.Y, region.Width, region.Height);

    private static int Clusters(int size) => int.Clamp(size, 1, CoreImage.Filters.MaximumClusters);

    // --- [ENCODING]

    internal static IO<Unit> Encode(CommandScope scope, Measurement measurement, MPSImage source, MPSImage destination) =>
        from extent in source.Colored
        from written in destination.Colored
        from encoded in measurement.Switch<Target, IO<Unit>>(new Target(scope, source, destination, extent),
            luminance: static (target, luminance) => Summarize(target, luminance.Statistic, luminance.Working),
            percentiles: static (target, percentiles) => Rank(target, Luminance(Region(target.Extent), percentiles.Working), [percentiles.Low, percentiles.High]),
            metering: static (target, metering) => Meter(target, metering.Meter, metering.Working),
            scope: static (target, scope) => Scoped(target, scope.Kind),
            clipping: Clip,
            palette: static (target, palette) =>
                from sized in IO.lift(Fault.Unless(palette.Size > 0, ImagingReason.Range, palette.Size))
                from clustered in Cluster(target, Region(target.Extent, palette.Region), Clusters(palette.Size))
                select clustered,
            lighting: Light,
            patches: static (target, patches) => patches.Placement.Switch<Target, IO<Unit>>(target,
                flat: static (held, flat) => held.Dispatch(Patches(flat), [held.Source]),
                latLong: static (held, latLong) => Viewed(held, latLong)),
            comparison: static (target, comparison) =>
                from reference in target.Scope.Image(comparison.Reference)
                from compared in target.Scope.Execute(new FrameDifference(target.Extent), [target.Source, reference], [target.Destination])
                select compared,
            temperature: static (target, temperature) => (
                from colors in target.Scratch
                from sampled in target.Scope.Dispatch(new ColorSamples { Region = Region(target.Extent, temperature.Region) }, colors, [target.Source])
                from total in Totaled(target.Scope, colors, Whole(target.Extent))
                from placed in target.Scope.Copy(total, target.Destination, new Rectangle(0, 0, 1, 1), Point.Empty)
                select placed).Bracket())
        select encoded;

    // --- [REDUCTIONS]

    private static IO<MPSTemporaryImage> Totaled(CommandScope scope, MPSImage values, Rectangle region) =>
        from rows in IO.lift(Fault.Unless(!region.IsEmpty, ImagingReason.Empty, region).Bind(_ => PixelExtent.Validated(Bounds.Width, region.Height)))
        from column in scope.Scratch(rows)
        from total in scope.Scratch(Bounds)
        from across in scope.Encode(new MPSImageReduceRowSum(scope.Device) { ClipRectSource = Clipped(region) }, values, column)
        from down in scope.Encode(new MPSImageReduceColumnSum(scope.Device) { ClipRectSource = Clipped(new Rectangle(0, 0, 1, region.Height)) }, column, total)
        select total;

    private static IO<Unit> Tabled(CommandScope scope, Seq<(MPSImage Values, Rectangle Region)> parts, MPSImage destination) =>
        parts.Map(static (part, index) => (part.Values, part.Region, Index: index))
            .TraverseM(part =>
                from total in Totaled(scope, part.Values, part.Region)
                from placed in scope.Copy(total, destination, new Rectangle(0, 0, 1, 1), new Point(part.Index, 0))
                select placed)
            .As()
            .Map(static _ => unit);

    private static IO<Unit> Averaged<T>(Target target, T samples) where T : unmanaged =>
        (from values in target.Scratch
         from sampled in target.Scope.Dispatch(samples, values, [target.Source])
         from total in Totaled(target.Scope, values, Whole(target.Extent))
         from written in target.Scope.Dispatch(new StatisticTexel { Reduced = Reduction.Mean }, target.Destination, [total])
         select written).Bracket();

    private static IO<Unit> Extreme(Target target, LuminanceSamples samples, Reduction reduction) =>
        (from values in target.Scratch
         from pair in target.Scope.Scratch(Bounds)
         from sampled in target.Scope.Dispatch(samples, values, [target.Source])
         from bounded in target.Scope.Encode(new MPSImageStatisticsMinAndMax(target.Scope.Device), values, pair)
         from written in target.Scope.Dispatch(new StatisticTexel { Reduced = reduction }, target.Destination, [pair])
         select written).Bracket();

    // --- [LEVELS]

    private static IO<Unit> Summarize(Target target, FrameStatistic statistic, Gamut working) =>
        (Luminance(Region(target.Extent), working) with { Logarithmic = statistic.Logarithmic.Flag }) switch {
            var samples => statistic.Quantile.Match(
                Some: rank => rank switch {
                    0f => Extreme(target, samples with { Uncovered = float.PositiveInfinity }, Reduction.Minimum),
                    1f => Extreme(target, samples with { Uncovered = float.NegativeInfinity }, Reduction.Maximum),
                    _ => Rank(target, samples, [rank]),
                },
                None: () => statistic.PerChannel ? Averaged(target, new ColorSamples { Region = Region(target.Extent) }) : Averaged(target, samples)),
        };

    private static IO<Unit> Rank(Target target, LuminanceSamples samples, Seq<float> ranks) =>
        (from levels in target.Scratch
         from sampled in target.Scope.Dispatch(samples, levels, [target.Source])
         from ranked in target.Scope.Execute(new Quantiles(target.Extent, ranks), [levels], [target.Destination])
         select ranked).Bracket();

    private static IO<Unit> Meter(Target target, Metering meter, Gamut working) {
        Rectangle window = meter.Window(target.Extent);
        return (
            from levels in target.Scratch
            from bounds in target.Scope.Scratch(Bounds)
            from weighted in target.Scratch
            from sampled in target.Scope.Dispatch(Luminance(Region(window), working), levels, [target.Source])
            from ranked in target.Scope.Execute(new Quantiles(target.Extent, [meter.Low, meter.High]), [levels], [bounds])
            from metered in target.Scope.Dispatch(
                new MeteringSamples { Center = Region(Rectangle.Inflate(window, -window.Width / 4, -window.Height / 4)), Border = 1f - meter.Center, Floor = FrameStatistic.Floor },
                weighted, [levels, bounds])
            from total in Totaled(target.Scope, weighted, window)
            from written in target.Scope.Dispatch(new StatisticTexel { Reduced = Reduction.Mean }, target.Destination, [total])
            select written).Bracket();
    }

    private static IO<Unit> Clip(Target target, Measurement.Clipping clipping) =>
        (from below in target.Scratch
         from above in target.Scratch
         from lowered in target.Scope.Dispatch(new ClippingSamples { Level = clipping.Levels.Low, Above = false.Flag }, below, [target.Source])
         from raised in target.Scope.Dispatch(new ClippingSamples { Level = clipping.Levels.High, Above = true.Flag }, above, [target.Source])
         from counted in Tabled(target.Scope, [(below, Whole(target.Extent)), (above, Whole(target.Extent))], target.Destination)
         select counted).Bracket();

    // --- [SCOPES]

    private static IO<Unit> Scoped(Target target, Scope kind) =>
        kind.Switch<Target, IO<Unit>>(target,
            histogram: Binned,
            waveform: static (held, waveform) => Tallied(held, waveform,
                plot => Terms.Of(new WaveformTerms { Width = plot.Width, Height = plot.Height, Luminance = waveform.Working.Luminance }).Called(Calls.Named(waveform))),
            vectorscope: static (held, vectorscope) => Tallied(held, vectorscope,
                plot => Terms.Of(new VectorscopeTerms { Width = plot.Width, Height = plot.Height, ToYpbpr = vectorscope.ToYpbpr, Reach = vectorscope.Reach }).Called(Calls.Named(vectorscope))),
            chromaticity: static (held, chromaticity) =>
                from linear in IO.lift(Fault.Unless(chromaticity.Signal.Transfer is Transfer.Linear, ImagingReason.Unsupported, chromaticity.Signal))
                from tallied in Tallied(held, chromaticity,
                    plot => Terms.Of(new ChromaticityTerms { Width = plot.Width, Height = plot.Height, ToXyz = chromaticity.Signal.Gamut.ToXyz }).Called(Calls.Named(chromaticity)))
                select tallied);

    private static IO<Unit> Tallied(Target target, Scope kind, Func<PixelExtent, Call> placement) {
        PixelExtent plot = Plot(kind, target.Extent);
        return (
            from bounded in IO.lift(Fault.Unless((long)plot.Width * plot.Height < MaximumCells, MetalReason.Oversize, (plot.Width, plot.Height)))
            from cells in target.Scratch
            from placed in target.Scope.Dispatch(placement(plot), cells, [target.Source])
            from counted in target.Scope.Execute(new CellCounts(target.Extent, plot, kind.Planes), [cells], [target.Destination])
            select counted).Bracket();
    }

    private static IO<Unit> Binned(Target target, Scope.Histogram histogram) {
        int entries = int.Max((int)BitOperations.RoundUpToPowerOf2((uint)histogram.Bins), (int)target.Scope.Device.GetMinimumLinearTextureAlignment(MTLPixelFormat.RGBA8Unorm) / sizeof(uint));
        return (
            from bounded in IO.lift(Fault.Unless(histogram.Bins <= ExactBins, MetalReason.Oversize, histogram.Bins))
            from bins in target.Scratch
            from placed in target.Scope.Dispatch(
                Terms.Of(new HistogramTerms { Luminance = histogram.Working.Luminance, BinsPerStop = histogram.BinsPerStop, TopStop = histogram.TopStop }).Called(Calls.Named(histogram)),
                bins, [target.Source])
            from counts in IO.lift(() => Allocated(target.Scope.Device, entries, bins.PixelFormat))
            from counted in IO.lift(() => {
                counts.Kernel.EncodeToCommandBuffer(target.Scope.Buffer, bins.Texture, counts.Counts, 0);
                return unit;
            })
            from written in target.Scope.Dispatch(new HistogramCounts(), target.Destination, [new MPSImage(counts.View, 4)])
            select written).Bracket();
    }

    private static Fin<(MPSImageHistogram Kernel, IMTLBuffer Counts, IMTLTexture View)> Allocated(IMTLDevice device, int entries, MTLPixelFormat source) {
        MPSImageHistogramInfo info = new() { NumberOfHistogramEntries = (nuint)entries, HistogramForAlpha = true, MinPixelValue = Vector4.Zero, MaxPixelValue = new Vector4(entries) };
        MPSImageHistogram kernel = new(device, ref info);
        nuint length = kernel.GetHistogramSize(source);
        return
            from sized in Fault.Unless(length == (nuint)entries * 4 * sizeof(uint), MetalReason.Mismatch, (length, entries))
            from counts in Optional(device.CreateBuffer(length, MTLResourceOptions.StorageModePrivate)).ToFin(Fault.Of(MetalReason.Refused, length))
            from view in Optional(counts.CreateTexture(
                    new MTLTextureDescriptor {
                        TextureType = MTLTextureType.k2D, PixelFormat = MTLPixelFormat.RGBA8Unorm, Width = (nuint)entries, Height = 4, Usage = MTLTextureUsage.ShaderRead,
                        StorageMode = MTLStorageMode.Private,
                    },
                    0, (nuint)entries * sizeof(uint)))
                .ToFin(Fault.Of(MetalReason.Refused, entries))
            select (kernel, counts, view);
    }

    // --- [CLUSTERS]

    private static IO<Unit> Cluster(Target target, SampleRegion region, int count) =>
        (from strip in IO.lift(PixelExtent.Validated(count, 1))
         from colors in target.Scratch
         from levels in target.Scratch
         from labels in target.Scratch
         from seeds in target.Scope.Scratch(strip)
         from means in target.Scope.Scratch(strip)
         from covered in target.Scope.Dispatch(new ColorSamples { Region = region }, colors, [target.Source])
         from levelled in target.Scope.Dispatch(Luminance(region, None), levels, [target.Source])
         from picked in target.Scope.Execute(new LevelPicks(target.Extent, count), [colors, levels], [seeds])
         from clustered in CoreImage.Filters.Cluster(target.Scope, colors, target.Extent, seeds, count, means)
         from labelled in target.Scope.Dispatch(new PaletteLabels(), labels, [colors, means])
         from gathered in target.Scope.Execute(new ClusterMoments(target.Extent, count), [colors, labels], [target.Destination])
         select gathered).Bracket();

    // --- [LIGHTING]

    private static IO<Unit> Light(Target target, Measurement.Lighting lighting) {
        PixelExtent bound = target.Extent.Fitted(lighting.Analysis);
        LightingRegions regions = LightingRegions.Of(bound);
        int clusters = Clusters(lighting.PaletteSize);
        return (
            from sized in IO.lift(Fault.Unless(lighting.PaletteSize > 0, ImagingReason.Range, lighting.PaletteSize))
            from colors in target.Scratch
            from scaled in target.Scope.Scratch(bound)
            from sample in target.Scope.Scratch(bound)
            from levels in target.Scope.Scratch(bound)
            from across in target.Scope.Scratch(bound)
            from down in target.Scope.Scratch(bound)
            from moments in target.Scope.Scratch(bound)
            from slopes in target.Scope.Scratch(bound)
            from logs in target.Scope.Scratch(bound)
            from ranks in target.Scope.Scratch(Strip(LuminanceBand.Ranks.Count, 1))
            from steepest in target.Scope.Scratch(Bounds)
            from palette in target.Scope.Scratch(Strip(clusters, 2))
            let whole = new Target(target.Scope, sample, ranks, bound)
            from covered in target.Scope.Dispatch(new ColorSamples { Region = Region(target.Extent) }, colors, [target.Source])
            from resampled in Filters.Encode(target.Scope, new ImageFilter.Scale(bound, Sampling.Linear), colors, scaled)
            from straightened in target.Scope.Dispatch(new ColorSamples { Region = Region(bound), Stored = true.Flag }, sample, [scaled])
            from leveled in target.Scope.Dispatch(new LightingLevels { Weights = lighting.Working.Luminance, Floor = FrameStatistic.Floor }, levels, [sample])
            from horizontal in Filters.Encode(target.Scope, Across, levels, across)
            from vertical in Filters.Encode(target.Scope, Down, levels, down)
            from turned in target.Scope.Dispatch(new LightingGradients(), moments, [levels, across, down])
            from sloped in target.Scope.Dispatch(new LightingGradients { Steepest = true.Flag }, slopes, [levels, across, down])
            from ranked in Rank(whole, Luminance(Region(regions.Subject), lighting.Working), LuminanceBand.Ranks)
            from bands in LuminanceBand.Items.TraverseM(band => Banded(whole, band, levels)).As()
            from logged in target.Scope.Dispatch(Luminance(Region(regions.Subject), lighting.Working) with { Logarithmic = true.Flag }, logs, [sample])
            from summed in Tabled(
                target.Scope,
                [(moments, regions.Subject), .. regions.Items.Map(region => ((MPSImage)levels, region)), .. bands.Map(band => ((MPSImage)band, regions.Subject)), (logs, regions.Subject)],
                target.Destination)
            from extreme in target.Scope.Encode(new MPSImageStatisticsMinAndMax(target.Scope.Device) { ClipRectSource = Clipped(regions.Subject) }, slopes, steepest)
            from first in target.Scope.Copy(steepest, target.Destination, new Rectangle(1, 0, 1, 1), new Point(Steepest, 0))
            from second in target.Scope.Copy(ranks, target.Destination, new Rectangle(0, 0, LuminanceBand.Ranks.Count, 1), new Point(Steepest + 1, 0))
            from clustered in Cluster(whole with { Destination = palette }, Region(regions.Subject), clusters)
            from third in target.Scope.Copy(palette, target.Destination, new Rectangle(0, 0, clusters, 2), new Point(0, 1))
            select unit).Bracket();
    }

    private static IO<MPSTemporaryImage> Banded(Target whole, LuminanceBand band, MPSImage levels) =>
        from banded in whole.Scratch
        from written in whole.Scope.Dispatch(band.Terms, banded, [whole.Source, levels, whole.Destination])
        select banded;

    // --- [CHARTS]

    private static Call Patches(ChartPlacement placement) {
        FrameQuad quad = placement.Quad;
        ColorChart chart = placement.Chart;
        Vector2 sides = new(
            (Vector2.Distance(quad.TopLeft, quad.TopRight) + Vector2.Distance(quad.BottomLeft, quad.BottomRight)) / 2f,
            (Vector2.Distance(quad.TopLeft, quad.BottomLeft) + Vector2.Distance(quad.TopRight, quad.BottomRight)) / 2f);
        Vector2 taps = Vector2.Max(Vector2.One, Vector2.Round(placement.Footprint * sides / new Vector2(chart.Columns, chart.Rows), MidpointRounding.ToEven));
        return Kernels.Of(new ChartPatches { Homography = quad.Homography, Columns = chart.Columns, TapsAcross = (int)taps.X, TapsDown = (int)taps.Y, Sides = sides });
    }

    private static IO<Unit> Viewed(Target target, ChartPlacement.LatLong latLong) {
        Projection.Equirectangular panorama = new(target.Extent);
        return (
            from view in target.Scope.Scratch(latLong.Lens.Extent)
            from warped in target.Scope.Dispatch(
                Calls.Warped(new PixelPass.Warped(
                    new PixelPass.Frame(),
                    [new WarpSample(new CoordinateMap.Reprojection(latLong.Lens, panorama, latLong.View.Rotation, Sampling.Nearest, panorama.Wrap), Vector4.One)])),
                view, [target.Source])
            from sampled in target.Dispatch(Patches(latLong), [view])
            select sampled).Bracket();
    }

    // --- [READ_BACK]

    internal static Fin<MeasuredValue> Read(Measurement measurement, ReadOnlyMemory2D<Vector4> texels) =>
        measurement.Switch<ReadOnlyMemory2D<Vector4>, Fin<MeasuredValue>>(texels,
            luminance: static (texels, luminance) => Counted(texels.Span[0, 0], luminance.Statistic).Map(MeasuredValue (texel) => new MeasuredValue.Statistic(texel)),
            percentiles: static (texels, percentiles) => Counted(texels.Span[0, 0], (percentiles.Low, percentiles.High)).Map(MeasuredValue (low) => new MeasuredValue.Levels(low.X, texels.Span[0, 1].X)),
            metering: static (texels, metering) => Counted(texels.Span[0, 0], metering.Meter).Map(MeasuredValue (texel) => new MeasuredValue.Stops((float)(double.Log2(Metering.MiddleGray) - texel.X))),
            scope: static (texels, scope) => new MeasuredValue.Counts(Planes(texels, scope.Kind.Planes)),
            clipping: static (texels, _) => new MeasuredValue.Clipped(Channels(texels.Span[0, 0]), Channels(texels.Span[0, 1])),
            palette: static (texels, palette) => PaletteEntry.Merge(Entries(texels, 0), palette.Working) switch {
                { IsEmpty: true } => Fault.Of(ImagingReason.Empty, (palette.Size, palette.Region)),
                var entries => new MeasuredValue.Palette(entries),
            },
            lighting: static (texels, lighting) => Lit(texels, lighting.Working, Clusters(lighting.PaletteSize)),
            patches: static (texels, patches) => toSeq(texels.Span.GetRowSpan(0).ToArray())
                .Map((texel, patch) => Fault.Unless(texel.W > 0f, ImagingReason.Empty, patches.Placement.Chart.D50.Count, patch).Map(_ => texel.AsVector3()))
                .Traverse(identity).As()
                .Bind(colors => ChartSamples.Validated(patches.Placement.Chart, patches.Working, colors))
                .Map(MeasuredValue (samples) => new MeasuredValue.Patches(samples)),
            comparison: static (texels, _) => Compared(texels),
            temperature: static (texels, temperature) =>
                Counted(texels.Span[0, 0], temperature.Region).Bind(texel => temperature.Working.Temperature(texel.AsVector3() / texel.W)).Map(MeasuredValue (value) => new MeasuredValue.Cct(value)));

    private static Fin<Vector4> Counted(Vector4 texel, object subject) => Fault.Unless(texel.W > 0f, ImagingReason.Empty, subject).Map(_ => texel);

    private static ImmutableArray<int> Channels(Vector4 counts) => [.. Seq(counts.X, counts.Y, counts.Z).Map(static count => int.CreateSaturating(float.Round(count)))];

    private static Seq<ReadOnlyMemory2D<float>> Planes(ReadOnlyMemory2D<Vector4> texels, int planes) =>
        toSeq(Range(0, planes)).Map(plane => {
            Memory2D<float> counts = new(GC.AllocateUninitializedArray<float>(texels.Height * texels.Width), texels.Height, texels.Width);
            for (int row = 0; row < counts.Height; row++)
                MemoryMarshal.Cast<Vector4, float>(texels.Span.GetRowSpan(row)).AsSpan2D(texels.Width, 4).GetColumn(plane).CopyTo(counts.Span.GetRowSpan(row));
            return (ReadOnlyMemory2D<float>)counts;
        }).Strict();

    private static Seq<PaletteEntry> Entries(ReadOnlyMemory2D<Vector4> texels, int top) =>
        toSeq(Range(0, texels.Width)).Map(at => new PaletteEntry(texels.Span[top, at].AsVector3(), texels.Span[top + 1, at].AsVector2(), texels.Span[top, at].W)).Filter(static entry => entry.Share > 0f);

    private static Fin<MeasuredValue> Compared(ReadOnlyMemory2D<Vector4> texels) =>
        PixelExtent.Validated(texels.Width, texels.Height - 1).Map(MeasuredValue (extent) => {
            Vector4 totals = texels.Span[extent.Height, 0];
            double peak = double.Max(1d, totals.Z);
            return new MeasuredValue.Comparison(
                10d * double.Log10(peak * peak * 3d * extent.Width * extent.Height / totals.X),
                totals.Y > 0f ? Some(double.Sqrt(totals.X / (double)totals.Y)) : None,
                new PixelFrame(Point.Empty, extent, extent, block => texels.Span[..extent.Height, ..].CopyTo(MemoryMarshal.Cast<float, Vector4>(block))));
        });

    private static Fin<MeasuredValue> Lit(ReadOnlyMemory2D<Vector4> texels, Gamut working, int clusters) =>
        Counted(texels.Span[0, Steepest + 1], working).Map(MeasuredValue (_) => {
            Seq<Vector4> sums = toSeq(texels.Span.GetRowSpan(0)[..Steepest].ToArray());
            Seq<Vector4> regions = sums.Skip(1).Take(RegionCount);
            HashMap<LuminanceBand, Vector4> bands = toHashMap(LuminanceBand.Items.Zip(sums.Skip(1 + RegionCount).Take(LuminanceBand.Items.Count)).Map(static entry => (entry.First, Centered(entry.Second))));
            Func<float, float> level = rank => float.Max(texels.Span[0, Steepest + 1 + LuminanceBand.Places[rank]].X, FrameStatistic.Floor);
            Func<Vector3, float> luma = color => float.Max(Vector3.Dot(working.Luminance, color), FrameStatistic.Floor);
            Vector2 asymmetry = Saturated(new Vector2(Asymmetry(regions[4], regions[5]), Asymmetry(regions[6], regions[7])));
            Vector2 turn = sums[0].Z > 0f ? sums[0].AsVector2() / sums[0].Z : Vector2.Zero;
            Vector2 direction = (0.42f * asymmetry) + (0.28f * Saturated(1.25f * (bands[LuminanceBand.Bright] - bands[LuminanceBand.Dark]).AsVector2()))
                + (0.18f * Saturated(bands[LuminanceBand.Upper].AsVector2())) + (0.12f * turn);
            (Vector3 key, Vector3 fill) = (bands[LuminanceBand.Key].AsVector3(), bands[LuminanceBand.Fill].AsVector3());
            (double overall, double subject) = (Mean(regions[0]).IfNone(0d), Mean(regions[1]).IfNone(0d));
            bool backlit =
                (from inside in Mean(regions[2]) from border in Mean(regions[0] - regions[2]) select border > inside * 1.35d && inside <= overall * 1.08d).Exists(identity)
                || Mean(regions[1] - regions[3]).Exists(edge => edge > subject * 1.25d && subject < overall * 1.05d);
            (float range, float steepest) = (float.Log2(level(0.95f)) - float.Log2(level(0.05f)), texels.Span[0, Steepest].X);
            float scale = steepest + (level(0.9f) - level(0.1f));
            return new MeasuredValue.Lighting(
                key, fill, bands[LuminanceBand.Ambient].AsVector3(), float.Log2(luma(key)) - float.Log2(luma(fill)), range,
                (float)(double.Log2(Metering.MiddleGray) - Mean(sums[^1]).IfNone(0d)), (float)overall,
                direction, scale > 0f ? steepest / scale : 0f, asymmetry.Length() * float.Min(1f, range / float.Log2(6f)), backlit,
                PaletteEntry.Merge(Entries(texels.Slice(0, 0, texels.Height, clusters), 1), working));
        });

    private static Vector4 Centered(Vector4 sums) => sums.W > 0f ? sums / sums.W : Vector4.Zero;

    private static Option<double> Mean(Vector4 sums) => sums.W > 0f ? (double)sums.X / sums.W : None;

    private static float Asymmetry(Vector4 positive, Vector4 negative) =>
        (from above in Mean(positive) from below in Mean(negative) select (float)((above - below) / (above + below))).IfNone(0f);

    private static Vector2 Saturated(Vector2 cue) => cue * float.Min(1f, 1f / cue.Length());
}
