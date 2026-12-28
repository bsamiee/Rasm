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
    private static PixelExtent Hotspot { get; } = PixelExtent.Validated(3, 1).ThrowIfFail();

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

    private static PixelExtent Table(int rows) => Strip((int)InternalMetalTypes.measured_columns, rows);

    private static Imaging_measured Pixels(imaging_reading reading, Rectangle region, Option<Gamut> working, bool stored)
        => new() {
            reading = reading, ranged = working.Match(Some: static _ => imaging_measure.light, None: static () => imaging_measure.peak),
            alpha = Held(stored), region = Region(region), floor = FrameStatistic.Floor, light = working.Map(Weights).IfNone(default(Light_weights)),
        };

    private static Imaging_measured Colors(Rectangle region, Option<Gamut> working, bool stored)
        => Pixels(imaging_reading.measures, region, working, stored) switch { var pixels => pixels with { measures = Channels(pixels.ranged) } };

    private static Imaging_measured Levels(Rectangle region, Option<Gamut> working, bool stored)
        => Pixels(imaging_reading.measures, region, working, stored) switch {
            var pixels => pixels with { measures = new imaging_measures { x = pixels.ranged, y = imaging_measure.peak, z = imaging_measure.least, w = imaging_measure.spread } },
        };

    private static imaging_measures Channels(imaging_measure level) => new() { x = imaging_measure.red, y = imaging_measure.green, z = imaging_measure.blue, w = level };

    private static Light_weights Weights(Gamut working) => new() { rgb = working.Luminance };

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
                target => Rank(target, Levels(Whole(target.Extent), percentiles.Working, stored), [percentiles.Low, percentiles.High])),
            Measurement.Metering metering => At(Texel, target => Meter(target, metering.Meter, metering.Working, stored)),
            Measurement.Scope plot => (target => target.Destination.Colored.Bind(written => Scoped(target, plot.Kind, written, input.Content.Code(), stored)),
                source => Plot(plot.Kind, source)),
            Measurement.ScopeCells cells => (target => ScopeCells(target, Placed(cells.Kind, Plot(cells.Kind, target.Extent), Held(stored))), Fin.Succ),
            Measurement.Clipping clipping => At(Table(2), target => {
                Imaging_measured pixels = Pixels(imaging_reading.clipping, Whole(target.Extent), None, stored);
                return Tabulate(target, [
                    pixels with { limits = new Vector2(clipping.Levels.Low, float.PositiveInfinity) },
                    pixels with { limits = new Vector2(float.NegativeInfinity, clipping.Levels.High) },
                ]);
            }),
            Measurement.Palette palette => At(Strip(Clusters(palette.Size), 2), target =>
                IO.lift(Fault.Unless(palette.Size > 0, ImagingReason.Range, palette.Size))
                    .Bind(_ => Cluster(target, Region(target.Extent, palette.Region), palette.Size))),
            Measurement.Lighting lighting => At(Strip(int.Max(s_steepest + 1 + LuminanceBand.Ranks.Count, Clusters(lighting.PaletteSize)), 3),
                target => Light(target, lighting, stored)),
            Measurement.Patches patches => At(Strip(patches.Placement.Chart.D50.Count, 1), target => Patches(target, patches.Placement)),
            Measurement.Reach reach => At(Hotspot, target => Reach(target, reach, stored)),
            Measurement.ChromaticProfile profile => At(Table(1 + profile.Bands.Count), target =>
                from windows in IO.lift(profile.Bands.TraverseM(band => Window(band.Region, target.Extent)).As())
                from read in Tabulate(target, Levels(Whole(target.Extent), profile.Working, stored).Cons(
                    profile.Bands.Zip(windows, (band, window) => band.Weight switch {
                        ChromaticWeight.Uniform => Colors(window, profile.Working, stored),
                        ChromaticWeight.Powered power => Colors(window, profile.Working, stored) with {
                            gain = 1f,
                            ranged_power = power.LumaPower,
                            chroma_power = power.ChromaPower,
                            offset = power.Floor,
                        },
                        ChromaticWeight.LinearLuma linear => Colors(window, profile.Working, stored) with {
                            gain = linear.Slope,
                            ranged_power = 1f,
                            offset = linear.Offset,
                        },
                    })))
                select read),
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
            Measurement.Temperature temperature => At(Texel, target => Measured(target.Scope,
                Colors(Rectangle.Intersect(temperature.Region.IfNone(Whole(target.Extent)), Whole(target.Extent)), None, stored), target.Destination, target.Source)),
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
            (var input, (Measurement.Tones or Measurement.Lighting) and var measurement)
                => (input.Content.Code() is metal_pixel_alpha.straight ? new Picture.Positional(input, new PositionalOperation.Premultiply()) : input, measurement),
            (var input, Measurement.Scope { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } color }) =>
                (Straight(new Picture.Point(input, color.Signal.Decode)), new Measurement.Scope(color with { Signal = color.Signal with { Transfer = new Transfer.Linear() } })),
            (var input, Measurement.ScopeCells { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } color }) =>
                (Straight(new Picture.Point(input, color.Signal.Decode)), new Measurement.ScopeCells(color with { Signal = color.Signal with { Transfer = new Transfer.Linear() } })),
            (var input, (Measurement.Palette or Measurement.Patches) and var measurement) => (Straight(input), measurement),
            var original => original,
        };

    private static metal_pixel_alpha Held(bool stored) => stored ? metal_pixel_alpha.premultiplied : metal_pixel_alpha.straight;

    private static bool Stored(Picture input) => input.Content.Code() is metal_pixel_alpha.premultiplied;

    private static Picture Straight(Picture input) => Stored(input) ? new Picture.Positional(input, new PositionalOperation.Unpremultiply()) : input;

    // --- [REDUCTIONS]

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

    private static IO<Unit> Measured(
        CommandScope scope, Imaging_measured pixels, MPSImage table, MPSImage picture, Option<MPSImage> reference = default, Option<MPSImage> ranks = default) {
        const int Side = (int)InternalMetalTypes.measured_tile_side, Group = (int)InternalMetalTypes.measured_group_side, Header = 4 * sizeof(uint);
        MTLSize tiles = new(Tiles(pixels.region.right - pixels.region.left), Tiles(pixels.region.bottom - pixels.region.top), 1);
        return from scratch in scope.Rented(Header + (nuint)tiles.Width * (nuint)tiles.Height * (nuint)InternalMetalTypes.measured_part_words * sizeof(uint))
               from cleared in scope.Stream.Blit(blit => blit.FillBuffer(scratch, new NSRange(0, Header), 0))
               from measured in scope.DispatchSlots(
                   KernelPrograms.Kernel(pixels, (long)Side * Side) with { Collective = Some(new ThreadgroupShape(new MTLSize(Group, Group, 1))) },
                   table, [Some(picture), reference, None, ranks], inputBuffer: Some(scratch), grid: Some(tiles))
               select measured;

        static int Tiles(int length) => int.Max(1, (length + Side - 1) / Side);
    }

    private static IO<Unit> Tabulate(Target target, Seq<Imaging_measured> rows)
        => rows.Map((pixels, row) => pixels with { row = (uint)row }).Strict().IterM(pixels => Measured(target.Scope, pixels, target.Destination, target.Source));

    private static Seq<(MPSImage Source, Rectangle Region, Point Place)> Tabled(Seq<MPSImage> totals) => totals.Map(static (total, index) => (total, s_texel, new Point(index, 0))).Strict();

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
            let error = Pixels(imaging_reading.difference, Whole(extent), None, stored)
            from values in target.Scratch
            from sampled in target.Scope.DispatchSlots(Parameters.Of(error).Called("imaging_quantities"), values, [Some(target.Source), Some(reference)])
            from quantile in target.Scope.Scratch(Texel)
            from ranked in Sorting.Ranked(target.Scope, [reach.Quantile], extent, values, quantile)
            from mean in target.Scope.Scratch(Texel)
            from averaged in Measured(target.Scope, error, mean, target.Source, Some(reference))
            from scaled in analysis == extent ? IO.pure(values) :
                target.Scope.Scratch(analysis).Bind(image => Filtering.Encode(target.Scope, new ImageFilter.Scale(analysis, Sampling.Linear), values, image).Map(_ => image))
            from boxed in width is 1 ? IO.pure(scaled) :
                target.Scope.Scratch(analysis).Bind(image => Filtering.Encode(target.Scope, new ImageFilter.Box(width, width), scaled, image).Map(_ => image))
            from hotspot in target.Scope.Scratch(Texel)
            from found in Measured(target.Scope, Colors(area, None, stored: true) with { column = Measured_column.peak }, hotspot, boxed)
            from placed in target.Scope.Copy(target.Destination, Tabled([hotspot, quantile, mean]))
            select placed).Bracket();
    }

    // --- [LEVELS]

    private static IO<Unit> Summarize(Target target, FrameStatistic statistic, Gamut working, bool stored) {
        Imaging_measured pixels = (statistic.PerChannel ? Colors(Whole(target.Extent), working, stored) : Levels(Whole(target.Extent), working, stored)) with { stops = statistic.Logarithmic.Flag };
        return statistic.Quantile.Match(
            Some: rank => rank switch {
                0f => Column(Measured_column.least),
                1f => Column(Measured_column.greatest),
                _ => Rank(target, pixels, [rank]),
            },
            None: () => Column(Measured_column.mean));

        IO<Unit> Column(Measured_column column) => Measured(target.Scope, pixels with { column = column }, target.Destination, target.Source);
    }

    private static IO<Unit> Rank(Target target, Imaging_measured pixels, Seq<float> ranks)
        => (from levels in target.Scratch
            from sampled in target.Scope.DispatchSlots(Parameters.Of(pixels).Called("imaging_quantities"), levels, [Some(target.Source)])
            from ranked in Sorting.Ranked(target.Scope, ranks, target.Extent, levels, target.Destination)
            select ranked).Bracket();

    private static IO<Unit> Meter(Target target, Metering meter, Gamut working, bool stored)
        => meter.Window(target.Extent) switch {
            { Width: > 0, Height: > 0 } window => (
                from bounds in target.Scope.Scratch(Bounds)
                let pixels = Levels(window, working, stored)
                from ranked in Rank(target with { Destination = bounds }, pixels, [meter.Low, meter.High])
                from metered in Measured(target.Scope, pixels with {
                    stops = true.Flag,
                    center = Region(Rectangle.Inflate(window, -window.Width / 4, -window.Height / 4)),
                    surround = meter.Center,
                    band = Measured_band.ranks,
                    low_rank = 0,
                    high_rank = 1,
                }, target.Destination, target.Source, ranks: Some<MPSImage>(bounds))
                select metered).Bracket(),
            var empty => IO.fail<Unit>(Fault.Of(ImagingReason.NoSamples, empty)),
        };

    // --- [SCOPES]

    private static imaging_scope Placed(Scope kind, PixelExtent plot, metal_pixel_alpha alpha) {
        imaging_scope scope = new() {
            alpha = alpha, columns = (uint)plot.Width, rows = (uint)plot.Height, planes = InternalMetalTypes.imaging_scope_planes, measures = Channels(imaging_measure.light),
        };
        return kind switch {
            Scope.Histogram.Highlights highlights => scope with {
                kind = imaging_scope_kind.histogram,
                light = Weights(highlights.Working),
                levels = new imaging_scope_levels { stops = true.Flag, start = 1f, bins = highlights.BinsPerStop, toe = 1f },
            },
            Scope.Histogram.Exposure exposure => scope with {
                kind = imaging_scope_kind.histogram,
                light = Weights(exposure.Working),
                levels = new imaging_scope_levels { stops = true.Flag, start = exposure.LowerBound(0), bins = exposure.Bins / (exposure.Stops.High - exposure.Stops.Low) },
            },
            Scope.Waveform waveform => scope with {
                kind = imaging_scope_kind.waveform,
                light = Weights(waveform.Working),
                levels = new imaging_scope_levels { bins = plot.Height },
            },
            Scope.Vectorscope vectorscope => scope with {
                kind = imaging_scope_kind.plane,
                planes = 1,
                to_plane = vectorscope.ToYpbpr * new Matrix4x4(
                    0f, 0f, 0f, 0f, vectorscope.Magnification, 0f, 0f, 0f, 0f, vectorscope.Magnification, 0f, 0f, 0.5f, 0.5f, 0f, 1f),
            },
            Scope.Chromaticity chromaticity => scope with {
                kind = imaging_scope_kind.plane,
                planes = 1,
                to_plane = chromaticity.Signal.Gamut.ToXyz * new Matrix4x4(1f, 0f, 0f, 1f, 0f, 1f, 0f, 1f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f),
            },
        };
    }

    private static IO<Unit> Scoped(Target target, Scope kind, PixelExtent plot, metal_pixel_alpha content, bool stored)
        => kind switch {
            Scope.Histogram histogram => target.Scope.Stream.Histogram(target.Destination, histogram).Bind(counts => Tallied(target, Placed(histogram, plot, content), counts)).Bracket(),
            Scope.Grid grid => target.Scope.Rented((nuint)plot.Width * (nuint)plot.Height * (nuint)InternalMetalTypes.imaging_scope_planes * sizeof(uint))
                .Bind(counts => Tallied(target, Placed(grid, plot, Held(stored)), counts)).Bracket(),
        };

    private static IO<Unit> Tallied(Target target, imaging_scope scope, IMTLBuffer counts)
        => from cleared in target.Scope.Stream.Blit(blit => blit.FillBuffer(counts, new NSRange(0, (nint)counts.Length), 0))
           from tallied in target.Scope.Dispatch(Parameters.Of(scope).Called("imaging_scope_tally"), target.Source, [], inputBuffer: Some(counts))
           from written in target.Scope.Dispatch(Parameters.Of(scope).Called("imaging_scope_tallies"), target.Destination, [], inputBuffer: Some(counts))
           select written;

    private static IO<Unit> ScopeCells(Target target, imaging_scope scope)
        => IO.lift(Fault.Unless((long)scope.columns * scope.rows < 1 << 24, MetalReason.Oversize, (scope.columns, scope.rows)))
            .Bind(_ => target.Dispatch(Parameters.Of(scope).Called("imaging_scope_cells"), [target.Source]));

    // --- [LIGHTING]

    private static IO<Unit> Cluster(Target target, Sample_region region, int count)
        => (from clustered in CoreImageRendering.ClusterMeans(target.Scope, target.Source, target.Extent, region, count, stored: false)
            from labels in target.Scope.Scratch(clustered.Extent)
            from labelled in target.Scope.Dispatch(CoreImageRendering.Labels(count), labels, [clustered.Colors, clustered.Means])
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
            from ranked in Rank(whole, Levels(subject, lighting.Working, stored: false), LuminanceBand.Ranks)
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
            Measurement.Clipping => Clipping(texels.Span.GetRowSpan(0), texels.Span.GetRowSpan(1)),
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
                UnitPoint place = hotspot.Z > 0f ? new UnitPoint(Fraction.Clamped(hotspot.X), Fraction.Clamped(hotspot.Y)) : UnitPoint.Center;
                return new MeasuredValue.Reach(place, texels.Span[0, 1].X, hotspot.Z, texels.Span[0, 2].Y / 3f);
            }),
            Measurement.ChromaticProfile profile => Fault.Unless(Cell(texels, 0, Measured_column.amount).X > 0f, ImagingReason.NoSamples, profile).Map(MeasuredValue (_) =>
                new MeasuredValue.ChromaticProfile(Cell(texels, 0, Measured_column.mean).W, profile.Bands.Map((_, index) => Cell(texels, index + 1, Measured_column.mean).AsVector3()).Strict())),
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
                temperature.Working.Temperature(texel.AsVector3())).Map(static MeasuredValue (value) => new MeasuredValue.Cct(value)),
        };

    private static Fin<Vector4> Counted(Vector4 texel, object subject) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, subject).Map(_ => texel);

    private static Vector4 Cell(ReadOnlyMemory2D<Vector4> texels, int row, Measured_column column) => texels.Span[row, (int)column];

    private static MeasuredValue.Clipped Clipping(ReadOnlySpan<Vector4> below, ReadOnlySpan<Vector4> above) {
        (Vector4 low, Vector4 high) = (Counted(below), Counted(above));
        return new MeasuredValue.Clipped([(int)low.X, (int)low.Y, (int)low.Z], [(int)high.X, (int)high.Y, (int)high.Z]) {
            Eligible = (int)below[(int)Measured_column.amount].Y, BelowAny = (int)low.W, AboveAny = (int)high.W,
        };

        static Vector4 Counted(ReadOnlySpan<Vector4> row) => Vector4.Round(row[(int)Measured_column.mean] * row[(int)Measured_column.amount].X, MidpointRounding.ToEven);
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
