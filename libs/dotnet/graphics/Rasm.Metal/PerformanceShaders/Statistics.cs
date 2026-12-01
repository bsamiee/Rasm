using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Metal.Encoding;
using Rasm.Metal.Graph;

namespace Rasm.Metal.PerformanceShaders;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct LightingSample;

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

    private static Rectangle Inset(PixelExtent extent, float share) => (Metering.Default with { Start = new Vector2(share), End = new Vector2(1f - share) }).Window(extent);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Statistics {
    internal static PixelExtent Texel { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();
    internal static PixelExtent Bounds { get; } = PixelExtent.Validated(2, 1).ThrowIfFail();

    private const int MaximumCells = 1 << 24;
    private const int RegionCount = 8;

    private static readonly int Steepest = RegionCount + LuminanceBand.Items.Count + 2;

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

    internal static SampleRegion Region(PixelExtent extent, Option<Rectangle> region = default) =>
        new Rectangle(0, 0, extent.Width, extent.Height) switch { var frame => Region(Rectangle.Intersect(region.IfNone(frame), frame)) };

    internal static LuminanceSamples Luminance(SampleRegion region, Option<Gamut> working) =>
        new() { Weights = working.Map(static gamut => gamut.Luminance).IfNone(Vector3.Zero), Region = region, Floor = FrameStatistic.Floor, Greatest = working.IsNone.Flag };

    private static int Clusters(int size) => int.Clamp(size, 1, CoreImage.Filters.MaximumClusters);

    // --- [ENCODING]

    internal static IO<Unit> Encode(CommandScope scope, Measurement measurement, MPSImage source, MPSImage destination) =>
        from extent in source.Colored
        from written in destination.Colored
        from encoded in measurement.Switch<Target, IO<Unit>>(new Target(scope, source, destination, extent),
            luminance: static (target, luminance) => Summarize(target, luminance.Statistic, luminance.Working),
            percentiles: static (target, percentiles) => Rank(target, Luminance(Region(target.Extent), percentiles.Working), [percentiles.Low, percentiles.High]),
            metering: static (target, metering) => Meter(target, metering.Meter, metering.Working),
            scope: static (target, scope) => Count(target, scope.Kind),
            clipping: Clip,
            palette: static (target, palette) =>
                from sized in IO.lift(Fault.Unless(palette.Size > 0, ImagingReason.Range, palette.Size))
                from clustered in Cluster(target, Region(target.Extent, palette.Region), Clusters(palette.Size))
                select clustered,
            lighting: Light,
            patches: static (target, patches) => target.Dispatch(Tapped(patches), [target.Source]),
            comparison: static (target, comparison) =>
                from reference in target.Scope.Image(comparison.Reference)
                from compared in target.Scope.Execute(new FrameDifference(target.Extent), [target.Source, reference], [target.Destination])
                select compared,
            temperature: static (target, temperature) => Sum(target, new ColorSamples { Region = Region(target.Extent, temperature.Region) }, mean: false))
        select encoded;

    // --- [LEVELS]

    private static IO<Unit> Summarize(Target target, FrameStatistic statistic, Gamut working) =>
        statistic.Quantile.Match(
            Some: rank => Rank(target, Samples(target.Extent, statistic, working), [rank]),
            None: () => statistic.PerChannel
                ? Sum(target, new ColorSamples { Region = Region(target.Extent) }, mean: true)
                : Sum(target, Samples(target.Extent, statistic, working), mean: true));

    private static LuminanceSamples Samples(PixelExtent extent, FrameStatistic statistic, Gamut working) =>
        Luminance(Region(extent), working) with { Logarithmic = statistic.Logarithmic.Flag };

    private static IO<Unit> Rank(Target target, LuminanceSamples samples, Seq<float> ranks) =>
        (from levels in target.Scratch
         from sampled in target.Scope.Dispatch(samples, levels, [target.Source])
         from ranked in target.Scope.Execute(new Quantiles(target.Extent, ranks), [levels], [target.Destination])
         select ranked).Bracket();

    private static IO<Unit> Sum<T>(Target target, T samples, bool mean) where T : unmanaged =>
        (from values in target.Scratch
         from sampled in target.Scope.Dispatch(samples, values, [target.Source])
         from summed in target.Scope.Execute(new WeightedSums(target.Extent, 1, mean), [values], [target.Destination])
         select summed).Bracket();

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
            from summed in target.Scope.Execute(new WeightedSums(target.Extent, 1, Mean: true), [weighted], [target.Destination])
            select summed).Bracket();
    }

    private static IO<Unit> Clip(Target target, Measurement.Clipping clipping) =>
        (from below in target.Scratch
         from above in target.Scratch
         from lowered in target.Scope.Dispatch(new ClippingSamples { Level = clipping.Levels.Low, Above = false.Flag }, below, [target.Source])
         from raised in target.Scope.Dispatch(new ClippingSamples { Level = clipping.Levels.High, Above = true.Flag }, above, [target.Source])
         from counted in target.Scope.Execute(new WeightedSums(target.Extent, 2, Mean: false), [below, above], [target.Destination])
         select counted).Bracket();

    // --- [SCOPES]

    private static IO<Unit> Count(Target target, Scope kind) {
        PixelExtent plot = Plot(kind, target.Extent);
        return (
            from bounded in IO.lift(Fault.Unless((long)plot.Width * plot.Height < MaximumCells, MetalReason.Oversize, (plot.Width, plot.Height)))
            from cells in target.Scratch
            from placed in target.Scope.Dispatch(Placed(kind, plot), cells, [target.Source])
            from counted in target.Scope.Execute(new CellCounts(target.Extent, plot, kind.Planes), [cells], [target.Destination])
            select counted).Bracket();
    }

    private static Call Placed(Scope kind, PixelExtent plot) =>
        kind.Switch(plot,
            histogram: static (plot, histogram) => Terms.Of(new HistogramTerms {
                Width = plot.Width, Height = plot.Height, Luminance = histogram.Working.Luminance, BinsPerStop = histogram.BinsPerStop, TopStop = histogram.TopStop,
            }).Called(Calls.Named(histogram)),
            waveform: static (plot, waveform) => Terms.Of(new WaveformTerms { Width = plot.Width, Height = plot.Height, Luminance = waveform.Working.Luminance }).Called(Calls.Named(waveform)),
            vectorscope: static (plot, vectorscope) => Terms.Of(new VectorscopeTerms { Width = plot.Width, Height = plot.Height, ToYpbpr = vectorscope.ToYpbpr, Reach = vectorscope.Reach })
                .Called(Calls.Named(vectorscope)),
            chromaticity: static (plot, chromaticity) => Terms.Of(new ChromaticityTerms { Width = plot.Width, Height = plot.Height, ToXyz = chromaticity.Signal.Gamut.ToXyz })
                .Record(Calls.Transferred(chromaticity.Signal.Transfer, inverted: true)).Called(Calls.Named(chromaticity, chromaticity.Signal.Transfer)));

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
         from labelled in target.Scope.Dispatch(new PaletteLabels { Count = count }, labels, [colors, means])
         from gathered in target.Scope.Execute(new ClusterMoments(target.Extent, count), [colors, labels], [target.Destination])
         select gathered).Bracket();

    // --- [LIGHTING]

    private static IO<Unit> Light(Target target, Measurement.Lighting lighting) {
        PixelExtent bound = target.Extent.Fitted(lighting.Analysis);
        LightingRegions regions = LightingRegions.Of(bound);
        int clusters = Clusters(lighting.PaletteSize);
        return (
            from sized in IO.lift(Fault.Unless(lighting.PaletteSize > 0, ImagingReason.Range, lighting.PaletteSize))
            from sample in target.Scope.Scratch(bound)
            from ranks in target.Scope.Scratch(Strip(LuminanceBand.Ranks.Count, 1))
            from sums in target.Scope.Scratch(Strip(Steepest, 1))
            from steepest in target.Scope.Scratch(Texel)
            from palette in target.Scope.Scratch(Strip(clusters, 2))
            let whole = new Target(target.Scope, sample, ranks, bound)
            from shrunk in target.Scope.Dispatch(new LightingSample(), sample, [target.Source])
            from ranked in Rank(whole, Luminance(Region(regions.Subject), lighting.Working), LuminanceBand.Ranks)
            from parts in Parts(lighting.Working, regions).TraverseM(call => Part(whole, call, ranks)).As()
            from summed in target.Scope.Execute(new WeightedSums(bound, parts.Count, Mean: false), parts, [sums])
            from extreme in Extreme(whole with { Destination = steepest }, lighting.Working, regions.Subject)
            from clustered in Cluster(whole with { Destination = palette }, Region(regions.Subject), clusters)
            from first in target.Scope.Copy(sums, target.Destination, new Rectangle(0, 0, Steepest, 1), Point.Empty)
            from second in target.Scope.Copy(steepest, target.Destination, new Rectangle(0, 0, 1, 1), new Point(Steepest, 0))
            from third in target.Scope.Copy(ranks, target.Destination, new Rectangle(0, 0, LuminanceBand.Ranks.Count, 1), new Point(Steepest + 1, 0))
            from fourth in target.Scope.Copy(palette, target.Destination, new Rectangle(0, 0, clusters, 2), new Point(0, 1))
            select unit).Bracket();
    }

    private static Seq<Call> Parts(Gamut working, LightingRegions regions) =>
        new LightingLevels { Weights = working.Luminance, Region = Region(regions.Subject), Floor = FrameStatistic.Floor } switch {
            var subject => Kernels.Of(new LightingGradients { Levels = subject })
                .Cons(regions.Items.Map(region => Kernels.Of(subject with { Region = Region(region) })))
                + LuminanceBand.Items.Map(band => Kernels.Of(new LightingBand {
                    Levels = subject, Low = LuminanceBand.Places[band.Low], High = LuminanceBand.Places[band.High], Placed = band.Placed.Flag, Lifted = band.Lifted.Flag,
                }))
                + Seq(Kernels.Of(Luminance(subject.Region, working) with { Logarithmic = true.Flag })),
        };

    private static IO<MPSImage> Part(Target sample, Call call, MPSImage ranks) =>
        from values in sample.Scratch
        from sampled in sample.Scope.Dispatch(call, values, [sample.Source, ranks])
        select (MPSImage)values;

    private static IO<Unit> Extreme(Target sample, Gamut working, Rectangle subject) =>
        (from slopes in sample.Scratch
         from sampled in sample.Scope.Dispatch(
             new LightingGradients { Levels = new LightingLevels { Weights = working.Luminance, Region = Region(subject), Floor = FrameStatistic.Floor }, Steepest = true.Flag }, slopes, [sample.Source])
         from bounded in sample.Scope.Execute(new Quantiles(sample.Extent, [1f]), [slopes], [sample.Destination])
         select bounded).Bracket();

    // --- [CHARTS]

    private static Call Tapped(Measurement.Patches patches) {
        FrameQuad quad = patches.Placement.Quad;
        ColorChart chart = patches.Placement.Chart;
        Vector2 sides = new(
            (Vector2.Distance(quad.TopLeft, quad.TopRight) + Vector2.Distance(quad.BottomLeft, quad.BottomRight)) / 2f,
            (Vector2.Distance(quad.TopLeft, quad.BottomLeft) + Vector2.Distance(quad.TopRight, quad.BottomRight)) / 2f);
        Vector2 taps = Vector2.Max(Vector2.One, Vector2.Round(patches.Placement.Footprint * sides / new Vector2(chart.Columns, chart.Rows), MidpointRounding.ToEven));
        return patches.Placement.Switch(
                new PatchesTerms { Homography = quad.Homography, Columns = chart.Columns, Rows = chart.Rows, TapsAcross = (int)taps.X, TapsDown = (int)taps.Y, Sides = sides },
                flat: static (terms, _) => Terms.Of(terms),
                latLong: static (terms, panorama) => Terms.Of(new PatchesLatLongTerms { Patches = terms, Rotation = panorama.View.Rotation, Lens = panorama.Lens.Terms }))
            .Called(Calls.Named(patches, patches.Placement));
    }

    // --- [READ_BACK]

    internal static Fin<MeasuredValue> Read(Measurement measurement, ReadOnlyMemory2D<Vector4> texels) =>
        measurement.Switch<ReadOnlyMemory2D<Vector4>, Fin<MeasuredValue>>(texels,
            luminance: static (texels, _) => Counted(texels.Span[0, 0]).Map(MeasuredValue (texel) => new MeasuredValue.Statistic(texel)),
            percentiles: static (texels, _) => Counted(texels.Span[0, 0]).Map(MeasuredValue (low) => new MeasuredValue.Levels(low.X, texels.Span[0, 1].X)),
            metering: static (texels, _) => Counted(texels.Span[0, 0]).Map(MeasuredValue (texel) => new MeasuredValue.Stops((float)(double.Log2(Metering.MiddleGray) - texel.X))),
            scope: static (texels, scope) => new MeasuredValue.Counts(Planes(texels, scope.Kind.Planes)),
            clipping: static (texels, _) => new MeasuredValue.Clipped(Channels(texels.Span[0, 0]), Channels(texels.Span[0, 1])),
            palette: static (texels, _) => Entries(texels, 0) switch {
                { IsEmpty: true } => Fault.Of(ImagingReason.Empty, texels.Width),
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
                Counted(texels.Span[0, 0]).Bind(texel => temperature.Working.Temperature(texel.AsVector3() / texel.W)).Map(MeasuredValue (value) => new MeasuredValue.Cct(value)));

    private static Fin<Vector4> Counted(Vector4 texel) => Fault.Unless(texel.W > 0f, ImagingReason.Empty, texel.W).Map(_ => texel);

    private static ImmutableArray<int> Channels(Vector4 counts) => [(int)counts.X, (int)counts.Y, (int)counts.Z];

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
            return new MeasuredValue.Comparison(new FrameComparison(
                10d * double.Log10(peak * peak * 3d * extent.Width * extent.Height / totals.X),
                totals.Y > 0f ? Some(double.Sqrt(totals.X / (double)totals.Y)) : None,
                new PixelFrame(Point.Empty, extent, extent, block => texels.Span[..extent.Height, ..].CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))));
        });

    private static Fin<MeasuredValue> Lit(ReadOnlyMemory2D<Vector4> texels, Gamut working, int clusters) =>
        Counted(texels.Span[0, Steepest + 1]).Map(MeasuredValue (_) => {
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
                Entries(texels.Slice(0, 0, texels.Height, clusters), 1));
        });

    private static Vector4 Centered(Vector4 sums) => sums.W > 0f ? sums / sums.W : Vector4.Zero;

    private static Option<double> Mean(Vector4 sums) => sums.W > 0f ? (double)sums.X / sums.W : None;

    private static float Asymmetry(Vector4 positive, Vector4 negative) =>
        (from above in Mean(positive) from below in Mean(negative) select (float)((above - below) / (above + below))).IfNone(0f);

    private static Vector2 Saturated(Vector2 cue) => cue * float.Min(1f, 1f / cue.Length());
}
