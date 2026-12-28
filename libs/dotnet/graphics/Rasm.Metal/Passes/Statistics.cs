using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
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
    private const uint PaletteTurns = 20;
    private const int Columns = (int)InternalMetalTypes.measured_columns;

    private static readonly Rectangle s_texel = new(0, 0, 1, 1);
    private static readonly int s_steepest = RegionCount + LuminanceBand.Items.Length + 2;
    private static readonly ImageFilter s_across = new ImageFilter.Correlation(3, 1, [-0.5f, 0f, 0.5f], WrapMode.Clamp);
    private static readonly ImageFilter s_down = new ImageFilter.Correlation(1, 3, [0.5f, 0f, -0.5f], WrapMode.Clamp);

    // --- [EXTENT]

    private static PixelExtent Plot(VideoScope kind, PixelExtent source)
        => kind is VideoScope.Waveform ? Strip(int.Min(kind.Plot.Width, source.Width), kind.Plot.Height) : kind.Plot;

    private static PixelExtent Strip(int width, int height) => PixelExtent.Validated(width, height).ThrowIfFail();

    private static Sample_region Region(Rectangle region) => new() { left = region.Left, top = region.Top, right = region.Right, bottom = region.Bottom };

    private static Rectangle Within(PixelExtent extent, Option<Rectangle> region) => Rectangle.Intersect(region.IfNone(Whole(extent)), Whole(extent));

    private static PixelExtent Table(int rows) => Strip(Columns, rows);

    private static Imaging_measured Pixels(imaging_reading reading, Rectangle region, Option<Gamut> working, bool stored)
        => new() {
            reading = reading, ranged = working.Match(Some: static _ => imaging_measure.light, None: static () => imaging_measure.peak),
            alpha = Held(stored), region = Region(region), floor = FrameStatistic.Floor, light = working.Map(Weights).IfNone(default(Light_weights)),
        };

    internal static Imaging_measured Colors(Rectangle region, Option<Gamut> working, bool stored)
        => Pixels(imaging_reading.measures, region, working, stored) switch { var pixels => pixels with { measures = Channels(pixels.ranged) } };

    private static Imaging_measured Levels(Rectangle region, Option<Gamut> working, bool stored)
        => Pixels(imaging_reading.measures, region, working, stored) switch {
            var pixels => pixels with { measures = new imaging_measures { x = pixels.ranged, y = imaging_measure.peak, z = imaging_measure.least, w = imaging_measure.spread } },
        };

    private static imaging_measures Channels(imaging_measure level) => new() { x = imaging_measure.red, y = imaging_measure.green, z = imaging_measure.blue, w = level };

    private static Light_weights Weights(Gamut working) => new() { rgb = working.Luminance };

    internal static Rectangle Whole(PixelExtent extent) => new(0, 0, extent.Width, extent.Height);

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
            Measurement.Histogram histogram => At(Strip(histogram.Scale.Bins, 1), target => Binned(target, histogram.Scale, input.Content.Code())),
            Measurement.Scope plot => (target => target.Destination.Colored.Bind(written => Scoped(target, Placed(plot.Kind, written, target.Extent, stored))),
                source => Plot(plot.Kind, source)),
            Measurement.ScopeCells cells => (target => ScopeCells(target, Placed(cells.Kind, Plot(cells.Kind, target.Extent), target.Extent, stored)), Fin.Succ),
            Measurement.Clipping clipping => At(Table(2), target => {
                Imaging_measured pixels = Pixels(imaging_reading.clipping, Whole(target.Extent), None, stored);
                return Tabulate(target, [
                    pixels with { limits = new Vector2(clipping.Levels.Low, float.PositiveInfinity) },
                    pixels with { limits = new Vector2(float.NegativeInfinity, clipping.Levels.High) },
                ]);
            }),
            Measurement.Palette palette => At(Strip(Clusters(palette.Size), 2), target => Cluster(target, Within(target.Extent, palette.Region), palette.Size, stored)),
            Measurement.Lighting lighting => At(Strip(int.Max(s_steepest + 1 + LuminanceBand.Ranks.Count, Clusters(lighting.PaletteSize)), 3),
                target => Light(target, lighting, stored)),
            Measurement.Patches patches => At(Strip(patches.Placement.Chart.Columns, patches.Placement.Chart.Rows), target => Patches(target, patches.Placement, stored)),
            Measurement.Reach reach => At(Hotspot, target => Reach(target, reach, stored)),
            Measurement.ChromaticProfile profile => At(Table(1 + profile.Bands.Count), target =>
                from windows in IO.lift(profile.Bands.TraverseM(band => Window(band.Region, target.Extent)).As())
                from read in Tabulate(target, Levels(Whole(target.Extent), profile.Working, stored).Cons(
                    profile.Bands.Zip(windows, (band, window) => Colors(window, profile.Working, stored) with {
                        gain = band.Gain,
                        ranged_power = band.LumaPower,
                        chroma_power = band.ChromaPower,
                        offset = band.Offset,
                    })))
                select read),
            Measurement.Tones tones => At(tones.Grid, target => Toned(target, tones, stored)),
            Measurement.Comparison comparison => (target => Compared(target, comparison, stored), static source => PixelExtent.Validated(source.Width + (2 * Columns), source.Height)),
            Measurement.Temperature temperature => At(Texel, target => Single(target, Colors(Within(target.Extent, temperature.Region), None, stored))),
        };
        return Work.Transform(input, (input.Content, measurement),
            (scope, _, source, destination) => source.Colored.Bind(extent => encode(new Target(scope, source, destination, extent))),
            (_, extent) => size(extent), cacheOutput: measurement is not Measurement.Histogram);

        static (Func<Target, IO<Unit>>, Func<PixelExtent, Fin<PixelExtent>>) At(PixelExtent extent, Func<Target, IO<Unit>> encode)
            => (encode, _ => extent);
    }

    private static (Picture Input, Measurement Measurement) Prepared(Picture.Measured measured)
        => (measured.Input, measured.Measurement) switch {
            (var input, Measurement.Reach reach) when Stored(input) != Stored(reach.Reference)
                => (Straight(input), reach with { Reference = Straight(reach.Reference) }),
            (var input, Measurement.Comparison comparison) when Stored(input) != Stored(comparison.Reference)
                => (Straight(input), comparison with { Reference = Straight(comparison.Reference) }),
            (var input, Measurement.Lighting measurement)
                => (input.Content.Code() is metal_pixel_alpha.straight ? new Picture.Positional(input, new PositionalOperation.Premultiply()) : input, measurement),
            (var input, Measurement.Scope { Kind: VideoScope.Chromaticity { Signal.Transfer: not Transfer.Linear } color }) =>
                (Straight(new Picture.Point(input, color.Signal.Decode)), new Measurement.Scope(color with { Signal = color.Signal with { Transfer = new Transfer.Linear() } })),
            (var input, Measurement.ScopeCells { Kind: VideoScope.Chromaticity { Signal.Transfer: not Transfer.Linear } color }) =>
                (Straight(new Picture.Point(input, color.Signal.Decode)), new Measurement.ScopeCells(color with { Signal = color.Signal with { Transfer = new Transfer.Linear() } })),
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

    private static Seq<(MPSImage Source, Rectangle Region, Point Place)> Tabled(Seq<MPSImage> totals) => totals.Map(static (total, index) => (total, s_texel, new Point(index, 0))).Strict();

    // --- [ANSWERS]

    private static IO<Unit> Answered(
        Target target, imaging_measurement_role role, Seq<Imaging_measured> rows, Func<PinnedMemory, imaging_measurement, imaging_measurement> asked,
        Option<MPSImage> reference = default, Option<MPSImage> quantities = default)
        => target.Scope.Record(nameof(Planners.imaging_measurement_plan), pins => asked(pins, Asked(pins, rows)), target.Extent, ((uint)role, target.Destination), [
            ((uint)imaging_measurement_role.picture, Some(target.Source)), ((uint)imaging_measurement_role.other, reference), ((uint)imaging_measurement_role.quantities, quantities),
        ]);

    private static unsafe imaging_measurement Asked(PinnedMemory pins, Seq<Imaging_measured> rows)
        => new() { rows = pins.Of<Imaging_measured>(rows.ToArray()), row_count = (nuint)rows.Count };

    private static IO<Unit> Quantified(Target target, Imaging_measured pixels, Option<MPSImage> reference = default)
        => Answered(target, imaging_measurement_role.quantities, [pixels], static (_, asked) => asked, reference);

    private static IO<Unit> Single(Target target, Imaging_measured pixels, Option<MPSImage> reference = default)
        => Answered(target, imaging_measurement_role.readings, [pixels], static (_, asked) => asked with { single = true.Flag }, reference);

    private static IO<Unit> Tabulate(Target target, Seq<Imaging_measured> rows)
        => Answered(target, imaging_measurement_role.readings, rows, static (_, asked) => asked);

    private static unsafe imaging_measurement Ranked(PinnedMemory pins, imaging_measurement asked, Seq<float> shares, imaging_ranks_order order)
        => asked with {
            ranks = pins.Of<imaging_ranks>(new[] { new imaging_ranks { shares = pins.Of<float>(shares.ToArray()), count = (nuint)shares.Count, order = order } }),
        };

    // --- [DIFFERENCE]

    private static Fin<Rectangle> Window(UnitRect area, PixelExtent extent)
        => Fault.Unless(Vector2.AllWhereAllBitsSet(Vector2.LessThanOrEqual(area.Low.Vector, area.High.Vector)), ImagingReason.Range, area).Map(_ => extent.Pixels(area));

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
            from sampled in Quantified(target with { Destination = values }, error, Some(reference))
            from quantile in target.Scope.Scratch(Texel)
            from ranked in Rank(target with { Destination = quantile }, error, [reach.Quantile], Some<MPSImage>(values))
            from mean in target.Scope.Scratch(Texel)
            from averaged in Single(target with { Destination = mean }, error, Some(reference))
            from scaled in analysis == extent ? IO.pure(values) :
                target.Scope.Scratch(analysis).Bind(image => Filtering.Encode(target.Scope, new ImageFilter.Scale(analysis, Sampling.Linear), values, image).Map(_ => image))
            from boxed in width is 1 ? IO.pure(scaled) :
                target.Scope.Scratch(analysis).Bind(image => Filtering.Encode(target.Scope, new ImageFilter.Box(width, width), scaled, image).Map(_ => image))
            from hotspot in target.Scope.Scratch(Texel)
            from found in Single(new Target(target.Scope, boxed, hotspot, analysis), Colors(area, None, stored: true) with { column = Measured_column.peak })
            from placed in target.Scope.Copy(target.Destination, Tabled([hotspot, quantile, mean]))
            select placed).Bracket();
    }

    private static IO<Unit> Compared(Target target, Measurement.Comparison comparison, bool stored)
        => (from reference in target.Scope.Image(comparison.Reference)
            let errors = Pixels(imaging_reading.errors, Whole(target.Extent), None, stored)
            from differences in target.Scratch
            from sampled in Quantified(target with { Destination = differences }, errors, Some(reference))
            from totals in target.Scope.Scratch(Table(2))
            from read in Answered(
                target with { Destination = totals }, imaging_measurement_role.readings, [errors, errors with { reading = imaging_reading.difference }], static (_, asked) => asked, Some(reference))
            from placed in target.Scope.Copy(target.Destination, [
                (differences, Whole(target.Extent), Point.Empty),
                (totals, new Rectangle(0, 0, Columns, 1), new Point(target.Extent.Width, 0)), (totals, new Rectangle(0, 1, Columns, 1), new Point(target.Extent.Width + Columns, 0)),
            ])
            select placed).Bracket();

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

        IO<Unit> Column(Measured_column column) => Single(target, pixels with { column = column });
    }

    private static IO<Unit> Rank(Target target, Imaging_measured pixels, Seq<float> shares, Option<MPSImage> quantities = default)
        => IO.lift(Fault.Unless(shares.ForAll(static share => share is >= 0f and <= 1f), ImagingReason.Range, shares))
            .Bind(_ => Answered(target, imaging_measurement_role.ranks, [pixels], (pins, asked) => Ranked(pins, asked, shares, imaging_ranks_order.first), quantities: quantities));

    private static IO<Unit> Meter(Target target, Metering meter, Gamut working, bool stored)
        => meter.Window(target.Extent) switch {
            { Width: > 0, Height: > 0 } window => Answered(target, imaging_measurement_role.readings, [
                Levels(window, working, stored) with {
                    stops = true.Flag,
                    center = Region(Rectangle.Inflate(window, -window.Width / 4, -window.Height / 4)),
                    surround = meter.Center,
                    band = Measured_band.ranks,
                    low_rank = 0,
                    high_rank = 1,
                },
            ], (pins, asked) => Ranked(pins, asked, [meter.Low, meter.High], imaging_ranks_order.ranged) with { single = true.Flag }),
            var empty => IO.fail<Unit>(Fault.Of(ImagingReason.NoSamples, empty)),
        };

    private static unsafe IO<Unit> Toned(Target target, Measurement.Tones tones, bool stored)
        => IO.lift(Fault.Unless(tones.Low >= 0f && tones.Low <= tones.High && tones.High <= 1f, ImagingReason.Range, (tones.Low, tones.High)))
            .Bind(_ => Answered(target, imaging_measurement_role.tones, [Levels(Whole(target.Extent), tones.Working, stored)], (pins, asked) => asked with {
                tiles = pins.Of<imaging_tiles>(new[] { new imaging_tiles { columns = (uint)tones.Grid.Width, rows = (uint)tones.Grid.Height, low = tones.Low, high = tones.High } }),
            }));

    // --- [SCOPES]

    private static imaging_scope Placed(HistogramScale scale, PixelExtent extent, metal_pixel_alpha alpha)
        => new() {
            kind = imaging_scope_kind.histogram, columns = (uint)scale.Bins, rows = 1, planes = HistogramScale.Planes,
            pixels = Colors(Whole(extent), scale.Working, stored: false) with { alpha = alpha },
            levels = scale switch {
                HistogramScale.Highlights highlights => new() { stops = true.Flag, start = 1f, bins = highlights.BinsPerStop, toe = 1f },
                HistogramScale.Exposure exposure => new() { stops = true.Flag, start = exposure.LowerBound(0), bins = exposure.Bins / (exposure.Stops.High - exposure.Stops.Low) },
            },
        };

    private static imaging_scope Placed(VideoScope kind, PixelExtent plot, PixelExtent extent, bool stored) {
        imaging_scope scope = new() {
            columns = (uint)plot.Width, rows = (uint)plot.Height, planes = (uint)kind.Planes,
            pixels = Colors(Whole(extent), kind is VideoScope.Waveform { Working: var working } ? Some(working) : None, stored),
        };
        return kind switch {
            VideoScope.Waveform => scope with { kind = imaging_scope_kind.waveform, levels = new imaging_scope_levels { bins = plot.Height } },
            VideoScope.Vectorscope vectorscope => scope with {
                kind = imaging_scope_kind.plane,
                to_plane = vectorscope.ToYpbpr * new Matrix4x4(
                    0f, 0f, 0f, 0f, vectorscope.Magnification, 0f, 0f, 0f, 0f, vectorscope.Magnification, 0f, 0f, 0.5f, 0.5f, 0f, 1f),
            },
            VideoScope.Chromaticity chromaticity => scope with {
                kind = imaging_scope_kind.plane,
                to_plane = chromaticity.Signal.Gamut.ToXyz * new Matrix4x4(1f, 0f, 0f, 1f, 0f, 1f, 0f, 1f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f),
            },
        };
    }

    private static IO<Unit> Binned(Target target, HistogramScale scale, metal_pixel_alpha alpha)
        => target.Scope.Stream.Histogram(target.Destination, scale).Bind(counts => Tallied(target, Placed(scale, target.Extent, alpha), counts)).Bracket();

    private static IO<Unit> Scoped(Target target, imaging_scope scope)
        => target.Scope.Rented((nuint)scope.columns * scope.rows * scope.planes * sizeof(uint)).Bind(counts => Tallied(target, scope, counts)).Bracket();

    private static unsafe IO<Unit> Tallied(Target target, imaging_scope scope, IMTLBuffer counts)
        => from tallied in target.Scope.Record([
               new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_measurement_plan)), pins => (nint)pins.Of<imaging_measurement>(new[] {
                   Asked(pins, [scope.pixels]) with { scope = pins.Of<imaging_scope_view>(new[] { new imaging_scope_view { drawing = new imaging_scope_drawing { scope = scope } } }) },
               }), target.Extent, [
                   new PlannedResource((uint)imaging_measurement_role.picture, Some<IMTLResource>(target.Source.Texture), Filled: true),
                   new PlannedResource((uint)imaging_measurement_role.tallies, Some<IMTLResource>(counts), Filled: false),
               ]) { Wanted = 1UL << (int)imaging_measurement_role.tallies },
           ], scope.kind)
           from written in target.Scope.Dispatch(KernelRecord.Of(scope).Called(ShaderFunction.ImagingScopeTallies) with { Buffers = [new BufferRange(counts)] }, target.Destination, [])
           select written;

    private static IO<Unit> ScopeCells(Target target, imaging_scope scope)
        => IO.lift(Fault.Unless((long)scope.columns * scope.rows < 1 << 24, MetalReason.Oversize, (scope.columns, scope.rows)))
            .Bind(_ => target.Dispatch(KernelRecord.Of(scope).Called(ShaderFunction.ImagingScopeCells), [target.Source]));

    // --- [LIGHTING]

    private static unsafe IO<Unit> Cluster(Target target, Rectangle region, int count, bool stored)
        => IO.lift(Fault.Unless(count > 0, ImagingReason.Range, count)).Bind(_ => Answered(target, imaging_measurement_role.palette, [Colors(region, None, stored)], (pins, asked) => asked with {
            palette = pins.Of<imaging_palette>(new[] { new imaging_palette { count = (uint)count, turns = PaletteTurns } }),
        }));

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
                .Bind(scaled => Quantified(new Target(target.Scope, scaled, sample, bound), Colors(frame, lighting.Working, stored))).Bracket()
            from leveled in target.Scope.Dispatch(KernelRecord.Of(new Lighting_levels { weights = lighting.Working.Luminance, floor = FrameStatistic.Floor }), levels, [sample])
            from horizontal in Filtering.Encode(target.Scope, s_across, levels, across)
            from vertical in Filtering.Encode(target.Scope, s_down, levels, down)
            from turned in target.Scope.Dispatch(KernelRecord.Of(new Lighting_gradients()), values, [levels, across, down])
            from momentsTotal in Totaled(target.Scope, values, subject)
            from sloped in target.Scope.Dispatch(KernelRecord.Of(new Lighting_gradients { steepest = true.Flag }), values, [levels, across, down])
            from bounds in use(() => new MPSImageStatisticsMinAndMax(target.Scope.Renderer.Device) { EdgeMode = MPSImageEdgeMode.Zero, ClipRectSource = Clipped(subject) })
            from extreme in target.Scope.Encode(bounds, values, steepest)
            from ranked in Rank(whole, Levels(subject, lighting.Working, stored: false), LuminanceBand.Ranks)
            from areaTotals in areas.MapM(region => Totaled(target.Scope, levels, region))
            from bandTotals in LuminanceBand.Items.MapM(band =>
                target.Scope.Dispatch(
                    KernelRecord.Of(new Lighting_band {
                        floor = FrameStatistic.Floor, low = LuminanceBand.Places[band.Low], high = LuminanceBand.Places[band.High], centroid = band.Centroid.Flag, excess = band.Excess.Flag,
                    }),
                    values, [sample, levels, ranks])
                    .Bind(_ => Totaled(target.Scope, values, subject)))
            from logged in Quantified(whole with { Destination = values }, Levels(subject, lighting.Working, stored: false) with { stops = true.Flag })
            from logTotal in Totaled(target.Scope, values, subject)
            from clustered in Cluster(whole with { Destination = palette }, subject, clusters, stored: false)
            from placed in target.Scope.Copy(target.Destination, [
                .. Tabled(momentsTotal.Cons(areaTotals + bandTotals).Add(logTotal)), (steepest, new Rectangle(1, 0, 1, 1), new Point(s_steepest, 0)),
                (ranks, new Rectangle(0, 0, LuminanceBand.Ranks.Count, 1), new Point(s_steepest + 1, 0)), (palette, new Rectangle(0, 0, clusters, 2), new Point(0, 1)),
            ])
            select placed).Bracket();

        Rectangle Inset(float share) => bound.Pixels(new UnitRect(UnitPoint.Clamped(new Vector2(share)), UnitPoint.Clamped(new Vector2(1f - share))));
    }

    // --- [CHARTS]

    private static unsafe IO<Unit> Patches(Target target, ChartPlacement placement, bool stored) {
        FrameQuad quad = placement.Quad;
        ColorChart chart = placement.Chart;
        Vector2 sides = new(
            (Vector2.Distance(quad.TopLeft, quad.TopRight) + Vector2.Distance(quad.BottomLeft, quad.BottomRight)) / 2f,
            (Vector2.Distance(quad.TopLeft, quad.BottomLeft) + Vector2.Distance(quad.TopRight, quad.BottomRight)) / 2f);
        return (
            from finite in IO.lift(Fault.Unless(sides.X is > 0f and < float.PositiveInfinity && sides.Y is > 0f and < float.PositiveInfinity, ImagingReason.Range, sides))
            let taps = Vector2.Max(Vector2.One, Vector2.Round(placement.Footprint * sides / new Vector2(chart.Columns, chart.Rows), MidpointRounding.ToEven))
            from sized in IO.lift(Fault.Unless((double)taps.X <= int.MaxValue && (double)taps.Y <= int.MaxValue, MetalReason.Oversize, taps))
            from viewed in placement.Panorama.Match(Some: held => Viewed(target, held.View, held.Lens), None: () => IO.pure(target))
            from sampled in Answered(viewed, imaging_measurement_role.patches, [Colors(Whole(viewed.Extent), None, stored)], (pins, asked) => asked with {
                patches = pins.Of<imaging_patches>(new[] {
                    new imaging_patches {
                        homography = quad.Homography, columns = (uint)chart.Columns, rows = (uint)chart.Rows, taps_across = (int)taps.X, taps_down = (int)taps.Y, sides = sides,
                    },
                }),
            })
            select sampled).Bracket();
    }

    private static IO<Target> Viewed(Target target, PanoramaView taken, Projection.Rectilinear lens) {
        Projection.Equirectangular panorama = new(target.Extent);
        return from view in target.Scope.Scratch(lens.Extent)
               from warped in WarpMaps.Drawn(target.Scope, target.Source, view, new Warp(new WarpMap.Lens(lens, panorama, taken.Rotation)) {
                   Sampler = new(Sampling.Nearest, panorama.Wrap.Across, panorama.Wrap.Down),
               })
               select target with { Source = view, Extent = lens.Extent };
    }

    // --- [READ_BACKS]

    internal static unsafe Seq<ReadOnlyMemory<uint>> Histogram(IMTLBuffer source, HistogramScale scale) {
        uint[] counts = new ReadOnlySpan<uint>((void*)source.Contents, scale.Bins * HistogramScale.Planes).ToArray();
        return toSeq(Range(0, HistogramScale.Planes)).Map(plane => (ReadOnlyMemory<uint>)counts.AsMemory(plane * scale.Bins, scale.Bins)).Strict();
    }

    internal static Fin<object> Read(Measurement measurement, ReadOnlyMemory2D<Vector4> texels) {
        return measurement switch {
            Measurement.Luminance luminance => Answered(luminance, Counted(texels.Span[0, 0], luminance.Statistic)),
            Measurement.Percentiles percentiles => Answered(percentiles, Counted(texels.Span[0, 0], (percentiles.Low, percentiles.High))
                .Map(low => new LevelRange(low.X, texels.Span[0, 1].X))),
            Measurement.Metering metering => Answered(metering, Counted(texels.Span[0, 0], metering.Meter).Map(static texel => (float)(double.Log2(Metering.MiddleGray) - texel.X))),
            Measurement.Histogram histogram => Fin.Fail<object>(Fault.Of(ImagingReason.Unsupported, histogram.Scale)),
            Measurement.Scope scope => Answered(scope, Planes(texels, scope.Kind.Planes)),
            Measurement.ScopeCells cells => Answered(cells, PixelExtent.Validated(texels.Width, texels.Height).Map(source => new ScopeCells(Plot(cells.Kind, source), texels))),
            Measurement.Clipping clipping => Answered(clipping, Fin.Succ(Clipping(texels.Span.GetRowSpan(0), texels.Span.GetRowSpan(1)))),
            Measurement.Palette palette => Answered(palette, Merged(texels, palette)),
            Measurement.Lighting lighting => Answered(lighting, Lit(texels, lighting.Working, Clusters(lighting.PaletteSize))),
            Measurement.Patches patches => Answered(patches, toSeq(texels.Span.ToArray().Cast<Vector4>())
                .Map((texel, patch) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, patches.Placement.Chart.D50.Count, patch).Map(_ => texel.AsVector3()))
                .Traverse(identity).As()
                .Bind(colors => ChartSamples.Validated(patches.Placement.Chart, patches.Working, colors))),
            Measurement.Reach reach => Answered(reach, Counted(texels.Span[0, 0], reach).Map(hotspot => {
                UnitPoint place = hotspot.Z > 0f ? new UnitPoint(Fraction.Clamped(hotspot.X), Fraction.Clamped(hotspot.Y)) : UnitPoint.Center;
                return new DifferenceReach(place, texels.Span[0, 1].X, hotspot.Z, texels.Span[0, 2].Y / 3f);
            })),
            Measurement.ChromaticProfile profile => Answered(profile, Fault.Unless(Cell(texels, 0, Measured_column.amount).X > 0f, ImagingReason.NoSamples, profile).Map(_ =>
                new ChromaProfile(Cell(texels, 0, Measured_column.mean).W, profile.Bands.Map((_, index) => Cell(texels, index + 1, Measured_column.mean).AsVector3()).Strict()))),
            Measurement.Tones tones => Answered(tones, Fin.Succ(new ReadOnlyMemory2D<Option<LevelRange>>(
                [.. texels.Span.ToArray().Cast<Vector4>().Select(static cell => cell.W > 0f ? Some(new LevelRange(cell.X, cell.Y)) : None)], texels.Height, texels.Width))),
            Measurement.Comparison comparison => Answered(comparison, PixelExtent.Validated(texels.Width - (2 * Columns), texels.Height).Bind(extent => Differing(texels, extent, comparison))),
            Measurement.Temperature temperature => Answered(temperature, Counted(texels.Span[0, 0], temperature.Region).Bind(texel =>
                temperature.Working.Temperature(texel.AsVector3()))),
        };

        static Fin<object> Answered<T>(IMeasurement<T> _, Fin<T> value) where T : notnull => value.Map(static object (held) => held);
    }

    private static Fin<Vector4> Counted(Vector4 texel, object subject) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, subject).Map(_ => texel);

    private static Vector4 Cell(ReadOnlyMemory2D<Vector4> texels, int row, Measured_column column) => texels.Span[row, (int)column];

    private static Fin<PictureComparison> Differing(ReadOnlyMemory2D<Vector4> texels, PixelExtent extent, Measurement.Comparison comparison) {
        (ReadOnlyMemory2D<Vector4> errors, ReadOnlyMemory2D<Vector4> joined) = (texels.Slice(0, extent.Width, 1, Columns), texels.Slice(0, extent.Width + Columns, 1, Columns));
        (double peak, Vector4 mean) = (float.Max(1f, Cell(errors, 0, Measured_column.greatest).W), Cell(joined, 0, Measured_column.mean));
        return Fault.Unless(Cell(joined, 0, Measured_column.amount).X > 0f, ImagingReason.NoSamples, comparison).Map(_ => new PictureComparison(
            10d * double.Log10(3d * peak * peak / mean.Z),
            mean.W > 0f ? Some(double.Sqrt(mean.Z / (double)mean.W)) : None,
            new PixelFrame(Point.Empty, extent, extent, new PixelContent.Values(),
                block => texels.Span[..extent.Height, ..extent.Width].CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))));
    }

    private static ClippedPixels Clipping(ReadOnlySpan<Vector4> below, ReadOnlySpan<Vector4> above) {
        (Vector4 low, Vector4 high) = (Counted(below), Counted(above));
        return new ClippedPixels([(int)low.X, (int)low.Y, (int)low.Z], [(int)high.X, (int)high.Y, (int)high.Z]) {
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

    private static Fin<Seq<PaletteEntry>> Merged(ReadOnlyMemory2D<Vector4> texels, Measurement.Palette palette) {
        Seq<PaletteEntry> entries = PaletteEntry.Merge(Entries(texels, 0), palette.Working);
        return Fault.Unless(!entries.IsEmpty, ImagingReason.NoSamples, (palette.Size, palette.Region)).Map(_ => entries);
    }

    private static Seq<PaletteEntry> Entries(ReadOnlyMemory2D<Vector4> texels, int top)
        => toSeq(Range(0, texels.Width)).Map(at => new PaletteEntry(texels.Span[top, at].AsVector3(), texels.Span[top + 1,
            at].AsVector2(), texels.Span[top, at].W)).Filter(static entry => entry.Share > 0f);

    private static Fin<MeasuredLighting> Lit(ReadOnlyMemory2D<Vector4> texels, Gamut working, int clusters)
        => Counted(texels.Span[0, s_steepest + 1], working).Map(_ => {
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
            return new MeasuredLighting(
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
