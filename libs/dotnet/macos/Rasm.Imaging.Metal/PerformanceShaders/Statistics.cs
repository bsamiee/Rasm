using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Metal.Encoding;
using Rasm.Imaging.Metal.Graph;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Metal.PerformanceShaders;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct SampleRegion(int Left, int Top, int Right, int Bottom) {
    internal static SampleRegion Of(Rectangle region) => new(region.Left, region.Top, region.Right, region.Bottom);

    internal static SampleRegion Of(PixelExtent extent, Option<Rectangle> region = default) =>
        new Rectangle(0, 0, extent.Width, extent.Height) switch { var frame => Of(Rectangle.Intersect(region.IfNone(frame), frame)) };
}

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct LuminanceSamples(Vector4 Weights, SampleRegion Region, float Floor, uint Greatest, uint Logarithmic, uint Stored) {
    internal static LuminanceSamples Of(SampleRegion region, Option<Gamut> working) =>
        new(new Vector4(working.Map(static gamut => gamut.Luminance).IfNone(Vector3.Zero), 0f), region, FrameStatistic.Floor, working.IsNone ? 1u : 0u, Logarithmic: 0u, Stored: 0u);

    internal static LuminanceSamples Logarithms(PixelExtent extent, Gamut working) => Of(SampleRegion.Of(extent), working) with { Logarithmic = 1u };
}

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct ColorSamples(SampleRegion Region, uint Stored);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct MeteringSamples(SampleRegion Center, float Border, float Floor);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct ClippingSamples(float Level, uint Above);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct PaletteLabels(int Count);

internal readonly record struct LightingSample;

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct LightingGradients(Vector4 Weights, SampleRegion Region, float Floor, uint Steepest);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct LightingLevels(Vector4 Weights, SampleRegion Region, float Floor);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct LightingBand(Vector4 Weights, SampleRegion Region, float Floor, int Low, int High, uint Placed, uint Lifted);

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
            range: static (_, _) => Bounds,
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

    private static int Clusters(int size) => int.Clamp(size, 1, CoreImage.Filters.MaximumClusters);

    // --- [ENCODING]

    internal static IO<Unit> Encode(CommandScope scope, Measurement measurement, MPSImage source, MPSImage destination) =>
        from extent in source.Colored
        from written in destination.Colored
        from encoded in measurement.Switch<Target, IO<Unit>>(new Target(scope, source, destination, extent),
            luminance: static (target, luminance) => Summarize(target, luminance.Statistic, luminance.Working),
            percentiles: static (target, percentiles) => Rank(target, LuminanceSamples.Of(SampleRegion.Of(target.Extent), percentiles.Working), [percentiles.Low, percentiles.High]),
            metering: static (target, metering) => Meter(target, metering.Meter, metering.Working),
            scope: static (target, scope) => Count(target, scope.Kind),
            clipping: Clip,
            range: static (target, range) => Rank(target, LuminanceSamples.Logarithms(target.Extent, range.Working), [0f, 1f]),
            palette: static (target, palette) =>
                from sized in IO.lift(Fault.Unless(palette.Size > 0, ImagingReason.Range, palette.Size))
                from clustered in Cluster(target, SampleRegion.Of(target.Extent, palette.Region), Clusters(palette.Size))
                select clustered,
            lighting: Light,
            patches: static (target, patches) => target.Dispatch(Tapped(patches), [target.Source]),
            comparison: static (target, comparison) =>
                from reference in target.Scope.Image(comparison.Reference)
                from compared in target.Scope.Execute(new FrameDifference(target.Extent), [target.Source, reference], [target.Destination])
                select compared,
            temperature: static (target, temperature) => Sum(target, new ColorSamples(SampleRegion.Of(target.Extent, temperature.Region), Stored: 0u), mean: false))
        select encoded;

    // --- [LEVELS]

    private static IO<Unit> Summarize(Target target, FrameStatistic statistic, Gamut working) =>
        statistic.Quantile.Match(
            Some: rank => Rank(target, Samples(target.Extent, statistic, working), [rank]),
            None: () => statistic.PerChannel
                ? Sum(target, new ColorSamples(SampleRegion.Of(target.Extent), Stored: 0u), mean: true)
                : Sum(target, Samples(target.Extent, statistic, working), mean: true));

    private static LuminanceSamples Samples(PixelExtent extent, FrameStatistic statistic, Gamut working) =>
        LuminanceSamples.Of(SampleRegion.Of(extent), working) with { Logarithmic = statistic.Logarithmic ? 1u : 0u };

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
            from sampled in target.Scope.Dispatch(LuminanceSamples.Of(SampleRegion.Of(window), working), levels, [target.Source])
            from ranked in target.Scope.Execute(new Quantiles(target.Extent, [meter.Low, meter.High]), [levels], [bounds])
            from metered in target.Scope.Dispatch(
                new MeteringSamples(SampleRegion.Of(Rectangle.Inflate(window, -window.Width / 4, -window.Height / 4)), 1f - meter.Center, FrameStatistic.Floor), weighted, [levels, bounds])
            from summed in target.Scope.Execute(new WeightedSums(target.Extent, 1, Mean: true), [weighted], [target.Destination])
            select summed).Bracket();
    }

    private static IO<Unit> Clip(Target target, Measurement.Clipping clipping) =>
        (from below in target.Scratch
         from above in target.Scratch
         from lowered in target.Scope.Dispatch(new ClippingSamples(clipping.Levels.Low, Above: 0u), below, [target.Source])
         from raised in target.Scope.Dispatch(new ClippingSamples(clipping.Levels.High, Above: 1u), above, [target.Source])
         from counted in target.Scope.Execute(new WeightedSums(target.Extent, 2, Mean: false), [below, above], [target.Destination])
         select counted).Bracket();

    // --- [SCOPES]

    private static IO<Unit> Count(Target target, Scope kind) {
        PixelExtent plot = Plot(kind, target.Extent);
        return (
            from bounded in IO.lift(Fault.Unless((long)plot.Width * plot.Height < MaximumCells, MetalReason.Oversize, (plot.Width, plot.Height)))
            from cells in target.Scratch
            from placed in target.Scope.Dispatch(Placed(kind, plot), cells, [target.Source])
            from counted in target.Scope.Execute(new CellCounts(target.Extent, plot, kind is Scope.Histogram or Scope.Waveform ? TracePlane.Items.Count : 1), [cells], [target.Destination])
            select counted).Bracket();
    }

    private static Call Placed(Scope kind, PixelExtent plot) =>
        kind.Switch(Terms.Empty.Signed(plot.Width).Signed(plot.Height),
            histogram: static (terms, histogram) => terms.Vector(histogram.Working.Luminance).Signed(histogram.BinsPerStop).Signed(histogram.TopStop).Called(Calls.Named(histogram)),
            waveform: static (terms, waveform) => terms.Vector(waveform.Working.Luminance).Called(Calls.Named(waveform)),
            vectorscope: static (terms, vectorscope) => terms.Matrix(vectorscope.ToYpbpr).Scalar(vectorscope.Reach).Called(Calls.Named(vectorscope)),
            chromaticity: static (terms, chromaticity) => terms.Matrix(chromaticity.ToXyz).Flag(true).Transferred(chromaticity.Encoding).Called(Calls.Named(chromaticity, chromaticity.Encoding)));

    // --- [CLUSTERS]

    private static IO<Unit> Cluster(Target target, SampleRegion region, int count) =>
        (from strip in IO.lift(PixelExtent.Validated(count, 1))
         from colors in target.Scratch
         from levels in target.Scratch
         from labels in target.Scratch
         from seeds in target.Scope.Scratch(strip)
         from means in target.Scope.Scratch(strip)
         from covered in target.Scope.Dispatch(new ColorSamples(region, Stored: 0u), colors, [target.Source])
         from levelled in target.Scope.Dispatch(LuminanceSamples.Of(region, None), levels, [target.Source])
         from picked in target.Scope.Execute(new LevelPicks(target.Extent, count), [colors, levels], [seeds])
         from clustered in CoreImage.Filters.Cluster(target.Scope, colors, target.Extent, seeds, count, means)
         from labelled in target.Scope.Dispatch(new PaletteLabels(count), labels, [colors, means])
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
            from ranked in Rank(whole, LuminanceSamples.Of(SampleRegion.Of(regions.Subject), lighting.Working), LuminanceBand.Ranks)
            from parts in Parts(lighting.Working, regions).TraverseM(call => Part(whole, call, ranks)).As()
            from summed in target.Scope.Execute(new WeightedSums(bound, parts.Count, Mean: false), parts, [sums])
            from extreme in Extreme(whole with { Destination = steepest }, lighting.Working, regions.Subject)
            from clustered in Cluster(whole with { Destination = palette }, SampleRegion.Of(regions.Subject), clusters)
            from first in target.Scope.Copy(sums, target.Destination, new Rectangle(0, 0, Steepest, 1), Point.Empty)
            from second in target.Scope.Copy(steepest, target.Destination, new Rectangle(0, 0, 1, 1), new Point(Steepest, 0))
            from third in target.Scope.Copy(ranks, target.Destination, new Rectangle(0, 0, LuminanceBand.Ranks.Count, 1), new Point(Steepest + 1, 0))
            from fourth in target.Scope.Copy(palette, target.Destination, new Rectangle(0, 0, clusters, 2), new Point(0, 1))
            select unit).Bracket();
    }

    private static Seq<Call> Parts(Gamut working, LightingRegions regions) {
        (Vector4 weights, SampleRegion subject) = (new Vector4(working.Luminance, 0f), SampleRegion.Of(regions.Subject));
        return Kernels.Of(new LightingGradients(weights, subject, FrameStatistic.Floor, Steepest: 0u))
            .Cons(regions.Items.Map(region => Kernels.Of(new LightingLevels(weights, SampleRegion.Of(region), FrameStatistic.Floor))))
            + LuminanceBand.Items.Map(band => Kernels.Of(new LightingBand(
                weights, subject, FrameStatistic.Floor, LuminanceBand.Places[band.Low], LuminanceBand.Places[band.High], band.Placed ? 1u : 0u, band.Lifted ? 1u : 0u)))
            + Seq(Kernels.Of(LuminanceSamples.Of(subject, working) with { Logarithmic = 1u }));
    }

    private static IO<MPSImage> Part(Target sample, Call call, MPSImage ranks) =>
        from values in sample.Scratch
        from sampled in sample.Scope.Dispatch(call, values, [sample.Source, ranks])
        select (MPSImage)values;

    private static IO<Unit> Extreme(Target sample, Gamut working, Rectangle subject) =>
        (from slopes in sample.Scratch
         from sampled in sample.Scope.Dispatch(
             new LightingGradients(new Vector4(working.Luminance, 0f), SampleRegion.Of(subject), FrameStatistic.Floor, Steepest: 1u), slopes, [sample.Source])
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
            Terms.Empty.Matrix(quad.Homography).Signed(chart.Columns).Signed(chart.Rows).Signed((int)taps.X).Signed((int)taps.Y).Pair(sides),
            flat: static (terms, _) => terms,
            latLong: static (terms, panorama) =>
                terms.Vector(new Vector4(panorama.View.Rotation.X, panorama.View.Rotation.Y, panorama.View.Rotation.Z, panorama.View.Rotation.W)).Projected(panorama.Lens))
            .Called(Calls.Named(patches, patches.Placement));
    }

    // --- [READ_BACK]

    internal static Fin<MeasuredValue> Read(Measurement measurement, ReadOnlyMemory2D<Vector4> texels) =>
        measurement.Switch<ReadOnlyMemory2D<Vector4>, Fin<MeasuredValue>>(texels,
            luminance: static (texels, _) => Counted(texels.Span[0, 0]).Map(MeasuredValue (texel) => new MeasuredValue.Statistic(texel)),
            percentiles: static (texels, _) => Levels(texels),
            metering: static (texels, _) => Counted(texels.Span[0, 0]).Map(MeasuredValue (texel) => new MeasuredValue.Stops((float)(double.Log2(Metering.MiddleGray) - texel.X))),
            scope: static (texels, scope) => new MeasuredValue.Counts(Planes(texels, scope.Kind is Scope.Histogram or Scope.Waveform ? TracePlane.Items.Count : 1)),
            clipping: static (texels, _) => new MeasuredValue.Clipped(Channels(texels.Span[0, 0]), Channels(texels.Span[0, 1])),
            range: static (texels, _) => Levels(texels),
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

    private static Fin<MeasuredValue> Levels(ReadOnlyMemory2D<Vector4> texels) =>
        Counted(texels.Span[0, 0]).Map(MeasuredValue (low) => new MeasuredValue.Levels(low.X, texels.Span[0, 1].X));

    private static ImmutableArray<int> Channels(Vector4 counts) => [(int)counts.X, (int)counts.Y, (int)counts.Z];

    private static ReadOnlyMemory2D<float> Planes(ReadOnlyMemory2D<Vector4> texels, int planes) {
        float[] counts = GC.AllocateUninitializedArray<float>(planes * texels.Height * texels.Width);
        Span2D<float> rows = new(counts, planes * texels.Height, texels.Width);
        for (int row = 0; row < rows.Height; row++)
            MemoryMarshal.Cast<Vector4, float>(texels.Span.GetRowSpan(row % texels.Height)).AsSpan2D(texels.Width, 4).GetColumn(row / texels.Height).CopyTo(rows.GetRowSpan(row));
        return new ReadOnlyMemory2D<float>(counts, planes * texels.Height, texels.Width);
    }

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
