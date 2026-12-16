using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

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

    private static Rectangle Inset(PixelExtent extent, float share) => Metering.Validated(0f, 1f, 0f, new Vector2(share), new Vector2(1f - share)).ThrowIfFail().Window(extent);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Statistics {
    internal static PixelExtent Texel { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();
    internal static PixelExtent Bounds { get; } = PixelExtent.Validated(2, 1).ThrowIfFail();

    private const int RegionCount = 8;

    private static readonly Rectangle s_texel = new(0, 0, 1, 1);
    private static readonly int s_steepest = RegionCount + LuminanceBand.Items.Count + 2;
    private static readonly ImageFilter s_across = new ImageFilter.Convolution(3, 1, [-0.5f, 0f, 0.5f], WrapMode.Clamp);
    private static readonly ImageFilter s_down = new ImageFilter.Convolution(1, 3, [0.5f, 0f, -0.5f], WrapMode.Clamp);

    // --- [EXTENT]

    internal static PixelExtent Extent(Measurement measurement, PixelExtent source)
        => measurement switch {
            Measurement.Luminance or Measurement.Metering or Measurement.Temperature => Texel,
            Measurement.Percentiles or Measurement.Clipping or Measurement.Reach => Bounds,
            Measurement.ChromaticProfile profile => Strip(1 + profile.Bands.Count, 1),
            Measurement.Tones tones => tones.Grid,
            Measurement.Scope scope => Plot(scope.Kind, source),
            Measurement.Palette palette => Strip(Clusters(palette.Size), 2),
            Measurement.Lighting lighting => Strip(int.Max(s_steepest + 1 + LuminanceBand.Ranks.Count, Clusters(lighting.PaletteSize)), 3),
            Measurement.Patches patches => Strip(patches.Placement.Chart.D50.Count, 1),
            Measurement.Comparison => Strip(source.Width, source.Height + 1),
        };

    private static PixelExtent Plot(Scope kind, PixelExtent source)
        => kind switch {
            Scope.Histogram histogram => Strip(histogram.Bins, 1),
            Scope.Waveform waveform => Strip(int.Min(waveform.Plot.Width, source.Width), waveform.Plot.Height),
            Scope.Vectorscope vectorscope => vectorscope.Plot,
            Scope.Chromaticity chromaticity => chromaticity.Plot,
        };

    private static PixelExtent Strip(int width, int height) => PixelExtent.Validated(width, height).ThrowIfFail();

    internal static Sample_region Region(Rectangle region) => new() { left = region.Left, top = region.Top, right = region.Right, bottom = region.Bottom };

    internal static Sample_region Region(PixelExtent extent, Option<Rectangle> region = default) => Region(Rectangle.Intersect(region.IfNone(Whole(extent)), Whole(extent)));

    internal static Luminance_samples Luminance(Sample_region region, Option<Gamut> working)
        => new() { weights = working.Map(static gamut => gamut.Luminance).IfNone(Vector3.Zero), region = region, floor = FrameStatistic.Floor, greatest = working.IsNone.Flag };

    private static Rectangle Whole(PixelExtent extent) => new(0, 0, extent.Width, extent.Height);

    private static MTLRegion Clipped(Rectangle region) => MTLRegion.Create2D(region.X, region.Y, region.Width, region.Height);

    private static int Clusters(int size) => int.Max(size, 1);

    // --- [ENCODING]

    internal static IO<Unit> Encode(CommandScope scope, Measurement measurement, MPSImage source, MPSImage destination)
        => from extent in source.Colored
           from written in destination.Colored
           let target = new Target(scope, source, destination, extent)
           from encoded in measurement switch {
               Measurement.Luminance luminance => Summarize(target, luminance.Statistic, luminance.Working),
               Measurement.Percentiles percentiles => Rank(target, Luminance(Region(target.Extent), percentiles.Working), [percentiles.Low, percentiles.High]),
               Measurement.Metering metering => Meter(target, metering.Meter, metering.Working),
               Measurement.Scope plot => Scoped(target, plot.Kind),
               Measurement.Clipping clipping => Clip(target, clipping),
               Measurement.Palette palette =>
                   IO.lift(Fault.Unless(palette.Size > 0, ImagingReason.Range, palette.Size))
                       .Bind(_ => Cluster(target, Region(target.Extent, palette.Region), palette.Size)),
               Measurement.Lighting lighting => Light(target, lighting),
               Measurement.Patches patches => Patches(target, patches.Placement),
               Measurement.Reach reach => Reach(target, reach),
               Measurement.ChromaticProfile profile => Chromatic(target, profile),
               Measurement.Tones tones =>
                   IO.lift(Fault.Unless(tones.Low >= 0f && tones.Low <= tones.High && tones.High <= 1f, ImagingReason.Range, (tones.Low, tones.High)))
                       .Bind(_ => target.Dispatch(Parameters.Of(new Tile_tones_parameters {
                           luminance = tones.Working.Luminance, columns = (uint)tones.Grid.Width, rows = (uint)tones.Grid.Height, low = tones.Low, high = tones.High,
                       }).Called("tile_tones") with { Tile = Some(new MTLSize(16, 16, 1)), WorkUnits = (long)extent.Width * extent.Height }, [source])),
               Measurement.Comparison comparison =>
                   target.Scope.Image(comparison.Reference).Bind(reference => target.Scope.Execute(new FrameDifference(target.Extent),
                       [target.Source, reference], [target.Destination])),
               Measurement.Temperature temperature => (
                   from colors in target.Scratch
                   from sampled in target.Scope.Dispatch(new Color_samples { region = Region(target.Extent, temperature.Region) }, colors, [target.Source])
                   from total in Totaled(target.Scope, colors, Whole(target.Extent))
                   from placed in target.Scope.Copy(target.Destination, [(total, s_texel, Point.Empty)])
                   select placed).Bracket(),
           }
           select encoded;

    // --- [REDUCTIONS]

    private static IO<MPSImage> Totaled(CommandScope scope, MPSImage values, Rectangle region)
        => region is { Width: > 0, Height: > 0 }
            ? from rows in IO.lift(PixelExtent.Validated(Bounds.Width, region.Height))
              from column in scope.Scratch(rows)
              from total in scope.Scratch(Bounds)
              from row in use(() => new MPSImageReduceRowSum(scope.Encoder.Device) { EdgeMode = MPSImageEdgeMode.Zero, ClipRectSource = Clipped(region) })
              from across in scope.Encode(row, values, column)
              from stack in use(() => new MPSImageReduceColumnSum(scope.Encoder.Device) {
                  EdgeMode = MPSImageEdgeMode.Zero,
                  ClipRectSource = Clipped(new Rectangle(0, 0, 1, region.Height)),
              })
              from down in scope.Encode(stack, column, total)
              select (MPSImage)total
            : IO.lift(PixelTable.Row(new Vector4[Bounds.Width])).Bind(scope.Table);

    private static IO<Seq<(MPSImage Source, Rectangle Region, Point Place)>> Tabled(CommandScope scope, Seq<(MPSImage Values, Rectangle Region)> parts)
        => parts.MapM(part => Totaled(scope, part.Values, part.Region)).Map(Tabled);

    private static Seq<(MPSImage Source, Rectangle Region, Point Place)> Tabled(Seq<MPSImage> totals)
        => totals.Map(static (total, index) => (total, s_texel, new Point(index, 0))).Strict();

    private static IO<Unit> Averaged<T>(Target target, T samples) where T : unmanaged
        => (from values in target.Scratch
            from sampled in target.Scope.Dispatch(samples, values, [target.Source])
            from total in Totaled(target.Scope, values, Whole(target.Extent))
            from written in target.Scope.Dispatch(new Statistic_texel { reduced = Reduction.mean }, target.Destination, [total])
            select written).Bracket();

    private static IO<Unit> Extreme(Target target, Luminance_samples samples, Reduction reduction)
        => (from values in target.Scratch
            from pair in target.Scope.Scratch(Bounds)
            from sampled in target.Scope.Dispatch(samples, values, [target.Source])
            from bounded in target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageStatisticsMinAndMax(d), values, pair)
            from written in target.Scope.Dispatch(new Statistic_texel { reduced = reduction }, target.Destination, [pair])
            select written).Bracket();

    // --- [DIFFERENCE]

    private static Fin<Rectangle> Window(UnitRect area, PixelExtent extent) => Metering.Validated(0f, 1f, 0f, area.Low.Vector, area.High.Vector).Map(meter => meter.Window(extent));

    private static IO<Unit> Reach(Target target, Measurement.Reach reach) {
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
            from sampled in target.Scope.Dispatch(new Reach_samples { region = Region(extent) }, values, [target.Source, reference])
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

    // --- [CHROMATICITY]

    private static IO<Unit> Chromatic(Target target, Measurement.ChromaticProfile profile)
        => (from values in target.Scratch
            let frame = Whole(target.Extent)
            let chroma = target.Scope.Dispatch(Parameters.Of(new Chromatic_chroma_samples { region = Region(frame) }).Called("chromatic_chroma"), values, [target.Source])
            let bands = profile.Bands.Map(band =>
                from window in IO.lift(Window(band.Region, target.Extent))
                let parameters = band.Weight switch {
                    ChromaticWeight.Uniform => new Chromatic_band_parameters { kind = Chromatic_weight_code.uniform },
                    ChromaticWeight.Powered power => new Chromatic_band_parameters {
                        kind = Chromatic_weight_code.powered, a = power.LumaPower, b = power.ChromaPower, c = power.Floor,
                    },
                    ChromaticWeight.LinearLuma linear => new Chromatic_band_parameters { kind = Chromatic_weight_code.linear_luma, a = linear.Offset, b = linear.Slope },
                }
                from sampled in target.Scope.Dispatch(
                    Parameters.Of(parameters with { luminance = profile.Working.Luminance, region = Region(window) }).Called("chromatic_band"), values, [target.Source])
                select window)
            from sums in chroma.Map(_ => frame).Cons(bands).MapM(sample => sample.Bind(region => Totaled(target.Scope, values, region)))
            from placed in target.Scope.Copy(target.Destination, Tabled(sums))
            select placed).Bracket();

    // --- [LEVELS]

    private static IO<Unit> Summarize(Target target, FrameStatistic statistic, Gamut working) {
        Luminance_samples samples = Luminance(Region(target.Extent), working) with { logarithmic = statistic.Logarithmic.Flag };
        return statistic.Quantile.Match(
            Some: rank => rank switch {
                0f => Extreme(target, samples with { uncovered = float.PositiveInfinity }, Reduction.minimum),
                1f => Extreme(target, samples with { uncovered = float.NegativeInfinity }, Reduction.maximum),
                _ => Rank(target, samples, [rank]),
            },
            None: () => statistic.PerChannel ? Averaged(target, new Color_samples { region = Region(target.Extent) }) : Averaged(target, samples));
    }

    private static IO<Unit> Rank(Target target, Luminance_samples samples, Seq<float> ranks)
        => (from levels in target.Scratch
            from sampled in target.Scope.Dispatch(samples, levels, [target.Source])
            from ranked in Sorting.Ranked(target.Scope, ranks, target.Extent, levels, target.Destination)
            select ranked).Bracket();

    private static IO<Unit> Meter(Target target, Metering meter, Gamut working)
        => meter.Window(target.Extent) switch {
            { Width: > 0, Height: > 0 } window => (
                from levels in target.Scratch
                from bounds in target.Scope.Scratch(Bounds)
                from weighted in target.Scratch
                from sampled in target.Scope.Dispatch(Luminance(Region(window), working), levels, [target.Source])
                from ranked in Sorting.Ranked(target.Scope, [meter.Low, meter.High], target.Extent, levels, bounds)
                from metered in target.Scope.Dispatch(
                    new Metering_samples {
                        center = Region(Rectangle.Inflate(window, -window.Width / 4, -window.Height / 4)),
                        border = 1f - meter.Center, floor = FrameStatistic.Floor,
                    },
                    weighted, [levels, bounds])
                from total in Totaled(target.Scope, weighted, window)
                from written in target.Scope.Dispatch(new Statistic_texel { reduced = Reduction.mean }, target.Destination, [total])
                select written).Bracket(),
            var empty => IO.fail<Unit>(Fault.Of(ImagingReason.NoSamples, empty)),
        };

    private static IO<Unit> Clip(Target target, Measurement.Clipping clipping)
        => (from below in target.Scratch
            from above in target.Scratch
            from lowered in target.Scope.Dispatch(new Clipping_samples { level = clipping.Levels.Low, above = false.Flag }, below, [target.Source])
            from raised in target.Scope.Dispatch(new Clipping_samples { level = clipping.Levels.High, above = true.Flag }, above, [target.Source])
            from counted in Tabled(target.Scope, [(below, Whole(target.Extent)), (above, Whole(target.Extent))])
            from placed in target.Scope.Copy(target.Destination, counted)
            select placed).Bracket();

    // --- [SCOPES]

    private static IO<Unit> Scoped(Target target, Scope kind)
        => (kind, target) switch {
            (Scope.Histogram histogram, _) => Binned(target, histogram),
            (Scope.Waveform waveform, _) => Tallied(target, waveform,
                plot => Parameters.Of(new Waveform_parameters {
                    width = plot.Width, height = plot.Height,
                    luminance = waveform.Working.Luminance,
                }).Called(ShaderCalls.Named(waveform))),
            (Scope.Vectorscope vectorscope, _) => Tallied(target, vectorscope,
                plot => Parameters.Of(new Vectorscope_parameters {
                    width = plot.Width, height = plot.Height,
                    to_ypbpr = vectorscope.ToYpbpr, reach = vectorscope.Reach,
                }).Called(ShaderCalls.Named(vectorscope))),
            (Scope.Chromaticity chromaticity, var held) =>
                IO.lift(Fault.Unless(chromaticity.Signal.Transfer is Transfer.Linear, ImagingReason.Unsupported, chromaticity.Signal))
                    .Bind(_ => Tallied(held, chromaticity,
                        plot => Parameters.Of(new Chromaticity_parameters {
                            width = plot.Width, height = plot.Height,
                            to_xyz = chromaticity.Signal.Gamut.ToXyz,
                        }).Called(ShaderCalls.Named(chromaticity)))),
        };

    private static IO<Unit> Tallied(Target target, Scope kind, Func<PixelExtent, KernelDispatch> placement) {
        PixelExtent plot = Plot(kind, target.Extent);
        return (
            from bounded in IO.lift(Fault.Unless((long)plot.Width * plot.Height < 1 << 24, MetalReason.Oversize, (plot.Width, plot.Height)))
            from cells in target.Scratch
            from placed in target.Scope.Dispatch(placement(plot), cells, [target.Source])
            from counted in target.Scope.Execute(new CellCounts(target.Extent, plot, kind.Planes), [cells], [target.Destination])
            select counted).Bracket();
    }

    private static IO<Unit> Binned(Target target, Scope.Histogram histogram) {
        uint entries = (uint)histogram.Bins;
        nuint length = entries * (nuint)histogram.Planes * sizeof(uint);
        Histogram_accumulate scale = histogram switch {
            Scope.Histogram.Highlights highlights => new() { bins_per_stop = highlights.BinsPerStop, floor = 1f, reference = 1f, linear_span = 1f },
            Scope.Histogram.Exposure exposure => new() {
                bins_per_stop = exposure.Bins / (exposure.Stops.High - exposure.Stops.Low), floor = exposure.LowerBound(0),
                reference = Metering.MiddleGray, origin = exposure.Stops.Low,
            },
        };
        return (
            from bounded in IO.lift(Fault.Unless(histogram.Bins is > 0 and <= 1 << 15, MetalReason.Oversize, histogram.Bins))
            from counts in target.Scope.Rented(length)
            from cleared in IO.lift(() => {
                using NSAutoreleasePool pool = new();
                using IMTLCommandBuffer root = target.Scope.Settled().RootCommandBuffer;
                return Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Binned))).Map(blit => {
                    using (blit) {
                        blit.FillBuffer(counts, new NSRange(0, (nint)length), 0);
                        blit.EndEncoding();
                    }

                    return unit;
                });
            })
            from accumulated in target.Scope.Dispatch(
                ShaderCalls.Kernel(new PixelKernel<Histogram_accumulate>(scale with { luminance = histogram.Working.Luminance, bins = entries })),
                target.Source, [], inputBuffer: Some(counts))
            from written in target.Scope.Dispatch(Parameters.NoArguments.Called("histogram_counts"), target.Destination, [], inputBuffer: Some(counts))
            select written).Bracket();
    }

    // --- [CLUSTERS]

    private static IO<Unit> Cluster(Target target, Sample_region region, int count)
        => (from clustered in CoreImageRendering.ClusterMeans(target.Scope, target.Source, target.Extent, region, count, stored: false)
            from labels in target.Scratch
            from labelled in target.Scope.Dispatch("palette_labels", labels, [clustered.Colors, clustered.Means], count)
            from gathered in target.Scope.Execute(new ClusterMoments(target.Extent, count), [clustered.Colors, labels], [target.Destination])
            select gathered).Bracket();

    // --- [LIGHTING]

    private static IO<Unit> Light(Target target, Measurement.Lighting lighting) {
        PixelExtent bound = target.Extent.Fitted(lighting.Analysis);
        LightingRegions regions = LightingRegions.Of(bound);
        Seq<Rectangle> areas = [
            regions.Frame, regions.Subject, regions.Center, regions.Rim,
            Rectangle.Intersect(Rectangle.FromLTRB((regions.Frame.Width + 1) / 2, 0, regions.Frame.Width, regions.Frame.Height), regions.Subject),
            Rectangle.Intersect(Rectangle.FromLTRB(0, 0, regions.Frame.Width / 2, regions.Frame.Height), regions.Subject),
            Rectangle.Intersect(Rectangle.FromLTRB(0, 0, regions.Frame.Width, regions.Frame.Height / 2), regions.Subject),
            Rectangle.Intersect(Rectangle.FromLTRB(0, (regions.Frame.Height + 1) / 2, regions.Frame.Width, regions.Frame.Height), regions.Subject),
        ];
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
            from covered in target.Scope.Dispatch(new Color_samples { region = Region(target.Extent) }, colors, [target.Source])
            from resampled in Filtering.Encode(target.Scope, new ImageFilter.Scale(bound, Sampling.Linear), colors, scaled)
            from straightened in target.Scope.Dispatch(new Color_samples { region = Region(bound), stored = true.Flag }, sample, [scaled])
            from leveled in target.Scope.Dispatch(new Lighting_levels { weights = lighting.Working.Luminance, floor = FrameStatistic.Floor }, levels, [sample])
            from horizontal in Filtering.Encode(target.Scope, s_across, levels, across)
            from vertical in Filtering.Encode(target.Scope, s_down, levels, down)
            from turned in target.Scope.Dispatch(new Lighting_gradients(), moments, [levels, across, down])
            from sloped in target.Scope.Dispatch(new Lighting_gradients { steepest = true.Flag }, slopes, [levels, across, down])
            from ranked in Rank(whole, Luminance(Region(regions.Subject), lighting.Working), LuminanceBand.Ranks)
            from bands in LuminanceBand.Items.MapM(band => Banded(whole, band, levels))
            from logged in target.Scope.Dispatch(Luminance(Region(regions.Subject), lighting.Working) with { logarithmic = true.Flag }, logs, [sample])
            from summed in Tabled(
                target.Scope,
                [(moments, regions.Subject), .. areas.Map(region => ((MPSImage)levels, region)), .. bands.Map(band => ((MPSImage)band, regions.Subject)), (logs, regions.Subject)])
            from bounds in use(() => new MPSImageStatisticsMinAndMax(target.Scope.Encoder.Device) { EdgeMode = MPSImageEdgeMode.Zero, ClipRectSource = Clipped(regions.Subject) })
            from extreme in target.Scope.Encode(bounds, slopes, steepest)
            from clustered in Cluster(whole with { Destination = palette }, Region(regions.Subject), clusters)
            from placed in target.Scope.Copy(target.Destination, [
                .. summed, (steepest, new Rectangle(1, 0, 1, 1), new Point(s_steepest, 0)),
                (ranks, new Rectangle(0, 0, LuminanceBand.Ranks.Count, 1), new Point(s_steepest + 1, 0)), (palette, new Rectangle(0, 0, clusters, 2), new Point(0, 1)),
            ])
            select placed).Bracket();
    }

    private static IO<MPSTemporaryImage> Banded(Target whole, LuminanceBand band, MPSImage levels)
        => from banded in whole.Scratch
           from written in whole.Scope.Dispatch(
               new Lighting_band {
                   floor = FrameStatistic.Floor, low = LuminanceBand.Places[band.Low], high = LuminanceBand.Places[band.High], placed = band.Placed.Flag, lifted = band.Lifted.Flag,
               },
               banded, [whole.Source, levels, whole.Destination])
           select banded;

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
            let dispatch = ShaderCalls.Kernel(new PixelKernel<Chart_patches>(parameters) { Taps = (long)parameters.taps_across * parameters.taps_down })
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
            from warp in IO.lift(ShaderCalls.Warped(new PixelPass.Warped(
                new PixelPass.Frame(),
                [new WarpSample(new CoordinateMap.Reprojection(latLong.Lens, panorama, latLong.View.Rotation, Sampling.Nearest, panorama.Wrap), Vector4.One)])))
            from warped in target.Scope.Dispatch(warp, view, [target.Source])
            from sampled in target.Dispatch(dispatch, [view])
            select sampled).Bracket();
    }

    // --- [READ_BACK]

    internal static Fin<MeasuredValue> Read(Measurement measurement, ReadOnlyMemory2D<Vector4> texels)
        => measurement switch {
            Measurement.Luminance luminance => Counted(texels.Span[0, 0], luminance.Statistic).Map(static MeasuredValue (texel) => new MeasuredValue.Statistic(texel)),
            Measurement.Percentiles percentiles => Counted(texels.Span[0, 0], (percentiles.Low, percentiles.High))
                .Map(MeasuredValue (low) => new MeasuredValue.Levels(low.X, texels.Span[0, 1].X)),
            Measurement.Metering metering => Counted(texels.Span[0, 0], metering.Meter).Map(static MeasuredValue (texel) =>
                new MeasuredValue.Stops((float)(double.Log2(Metering.MiddleGray) - texel.X))),
            Measurement.Scope scope => Planes(texels, scope.Kind.Planes).Map(static MeasuredValue (planes) => new MeasuredValue.Counts(planes)),
            Measurement.Clipping => new MeasuredValue.Clipped(Channels(texels.Span[0, 0]), Channels(texels.Span[0, 1])),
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
                    Enumerable.Range(0, pixels.Length).Select(index => (pixels.Span[index].X, pixels.Span[index].Y)).ToArray()))
                : Fault.Of(ImagingReason.Unsupported, tones.Grid),
            Measurement.Comparison => PixelExtent.Validated(texels.Width, texels.Height - 1).Map(MeasuredValue (extent) => {
                Vector4 totals = texels.Span[extent.Height, 0];
                double peak = double.Max(1d, totals.Z);
                return new MeasuredValue.Comparison(
                    10d * double.Log10(peak * peak * 3d * extent.Width * extent.Height / totals.X),
                    totals.Y > 0f ? Some(double.Sqrt(totals.X / (double)totals.Y)) : None,
                    new PixelFrame(Point.Empty, extent, extent, new PixelContent.Values(),
                        block => texels.Span[..extent.Height, ..].CopyTo(MemoryMarshal.Cast<float, Vector4>(block))));
            }),
            Measurement.Temperature temperature => Counted(texels.Span[0, 0], temperature.Region).Bind(texel =>
                temperature.Working.Temperature(texel.AsVector3() / texel.W)).Map(static MeasuredValue (value) => new MeasuredValue.Cct(value)),
        };

    private static Fin<Vector4> Counted(Vector4 texel, object subject) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, subject).Map(_ => texel);

    private static ImmutableArray<int> Channels(Vector4 counts)
        => [.. Seq(counts.X, counts.Y, counts.Z).Map(static count => int.CreateSaturating(float.Round(count, MidpointRounding.ToEven)))];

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
            Seq<Vector4> sums = toSeq(texels.Span.GetRowSpan(0)[..s_steepest].ToArray());
            Seq<Vector4> regions = sums.Skip(1).Take(RegionCount);
            HashMap<LuminanceBand, Vector4> bands = toHashMap(LuminanceBand.Items.Zip(sums.Skip(1 + RegionCount).Take(LuminanceBand.Items.Count))
                .Map(static entry => (entry.First, Centered(entry.Second))));
            Func<float, float> level = rank => float.Max(texels.Span[0, s_steepest + 1 + LuminanceBand.Places[rank]].X, FrameStatistic.Floor);
            Func<Vector3, float> luma = color => float.Max(Vector3.Dot(working.Luminance, color), FrameStatistic.Floor);
            Vector2 asymmetry = Saturated(new Vector2(Asymmetry(regions[4], regions[5]), Asymmetry(regions[6], regions[7])));
            Vector2 turn = sums[0].Z > 0f ? sums[0].AsVector2() / sums[0].Z : Vector2.Zero;
            Vector2 direction = 0.42f * asymmetry + 0.28f * Saturated(1.25f * (bands[LuminanceBand.Bright] - bands[LuminanceBand.Dark]).AsVector2())
                + 0.18f * Saturated(bands[LuminanceBand.Upper].AsVector2()) + 0.12f * turn;
            (Vector3 key, Vector3 fill) = (bands[LuminanceBand.Key].AsVector3(), bands[LuminanceBand.Fill].AsVector3());
            (double overall, double subject) = (Mean(regions[0]).IfNone(0d), Mean(regions[1]).IfNone(0d));
            bool backlit =
                (from inside in Mean(regions[2]) from border in Mean(regions[0] - regions[2]) select border > inside * 1.35d && inside <= overall * 1.08d).Exists(identity)
                || Mean(regions[1] - regions[3]).Exists(edge => edge > subject * 1.25d && subject < overall * 1.05d);
            (float range, float steepest) = (float.Log2(level(0.95f)) - float.Log2(level(0.05f)), texels.Span[0, s_steepest].X);
            float scale = steepest + (level(0.9f) - level(0.1f));
            return new MeasuredValue.Lighting(
                key, fill, bands[LuminanceBand.Ambient].AsVector3(), float.Log2(luma(key)) - float.Log2(luma(fill)), range,
                (float)(double.Log2(Metering.MiddleGray) - Mean(sums[^1]).IfNone(0d)), (float)overall,
                direction, scale > 0f ? steepest / scale : 0f, asymmetry.Length() * float.Min(1f, range / float.Log2(6f)), backlit,
                PaletteEntry.Merge(Entries(texels.Slice(0, 0, texels.Height, clusters), 1), working));
        });

    private static Vector4 Centered(Vector4 sums) => sums.W > 0f ? sums / sums.W : Vector4.Zero;

    private static Option<double> Mean(Vector4 sums) => sums.W > 0f ? (double)sums.X / sums.W : None;

    private static float Asymmetry(Vector4 positive, Vector4 negative)
        => (from above in Mean(positive) from below in Mean(negative) select (float)((above - below) / (above + below))).IfNone(0f);

    private static Vector2 Saturated(Vector2 cue) => cue * float.Min(1f, 1f / cue.Length());
}
