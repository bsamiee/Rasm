using System.ComponentModel;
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
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;
using Wacton.Unicolour;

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
    [Description("Pixels a measurement counts, and what their light is weighed by")]
    private sealed record Sample(Target Target, Rectangle Region, Option<MPSImage> Within, Gamut Working, bool Stored) {
        internal Imaging_measured Colors => Statistics.Colors(Region, Working, Stored);

        internal Imaging_measured Levels(imaging_measure ranged)
            => Pixels(imaging_reading.measures, Region, ranged, Working, Stored) with {
                measures = new imaging_measures { x = ranged, y = imaging_measure.peak, z = imaging_measure.least, w = imaging_measure.spread },
            };

        internal Imaging_measured Read(imaging_reading reading) => Pixels(reading, Region, imaging_measure.peak, None, Stored);

        internal Sample Into(MPSImage destination) => this with { Target = Target with { Destination = destination } };
    }

    internal static PixelExtent Texel { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();
    internal static PixelExtent Bounds { get; } = PixelExtent.Validated(2, 1).ThrowIfFail();

    private const int RegionCount = 8;
    private const uint PaletteTurns = 20;
    private const int Columns = (int)InternalMetalTypes.measured_columns;

    private static readonly Rectangle s_texel = new(0, 0, 1, 1);
    private static readonly int s_steepest = RegionCount + LuminanceBand.Items.Length + 2;
    private static readonly ImageFilter.Correlation s_across = new(3, 1, [-0.5f, 0f, 0.5f], WrapMode.Clamp);
    private static readonly ImageFilter.Correlation s_down = new(1, 3, [0.5f, 0f, -0.5f], WrapMode.Clamp);

    // --- [EXTENT]

    private static Fin<PixelExtent> Plot(VideoScope kind, PixelExtent source)
        => kind is VideoScope.Waveform ? PixelExtent.Validated(int.Min(kind.Plot.Width, source.Width), kind.Plot.Height) : kind.Plot;

    private static PixelExtent Strip(int width, int height) => PixelExtent.Validated(width, height).ThrowIfFail();

    private static Sample_region Region(Rectangle region) => new() { left = region.Left, top = region.Top, right = region.Right, bottom = region.Bottom };

    private static Fin<Rectangle> Window(UnitRect area, PixelExtent extent)
        => extent.Pixels(area) switch {
            { Width: > 0, Height: > 0 } window => window,
            var empty => Fault.Of(ImagingReason.NoSamples, empty),
        };

    private static Imaging_measured Pixels(imaging_reading reading, Rectangle region, imaging_measure ranged, Option<Gamut> working, bool stored)
        => new() {
            reading = reading, ranged = ranged, alpha = Held(stored), region = Region(region), floor = FrameStatistic.Floor, light = working.Map(Weights).IfNone(default(Light_weights)),
        };

    internal static Imaging_measured Colors(Rectangle region, Option<Gamut> working, bool stored) {
        imaging_measure ranged = working.IsSome ? imaging_measure.light : imaging_measure.peak;
        return Pixels(imaging_reading.measures, region, ranged, working, stored) with {
            measures = new imaging_measures { x = imaging_measure.red, y = imaging_measure.green, z = imaging_measure.blue, w = ranged },
        };
    }

    private static Light_weights Weights(Gamut working) => new() { rgb = working.Luminance };

    internal static Rectangle Whole(PixelExtent extent) => new(0, 0, extent.Width, extent.Height);

    private static MTLRegion Clipped(Rectangle region) => MTLRegion.Create2D(region.X, region.Y, region.Width, region.Height);

    // --- [ENCODING]

    internal static Work Plan(Picture.Measured measured) {
        (Picture input, Measurement measurement) = Prepared(measured);
        (Func<Sample, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>> size) = measurement switch {
            Measurement.Statistics statistics => At(Columns, 1, sample => Described(sample, statistics)),
            Measurement.Luminance luminance => At(1, 1, sample => Summarize(sample, luminance.Statistic)),
            Measurement.Percentiles percentiles => At(percentiles.Shares.Count, 1,
                sample => Rank(sample, sample.Levels(percentiles.Of), percentiles.Shares.Map(static share => (float)share).Strict())),
            Measurement.Tones tones => At(tones.Grid.Width, tones.Grid.Height, sample => Toned(sample, tones)),
            Measurement.Clipping { Levels: var levels } => At(Columns, 3, sample => Tabulate(sample, [
                Beyond(sample, levels.Low, float.PositiveInfinity), Beyond(sample, float.NegativeInfinity, levels.High), Beyond(sample, levels.Low, levels.High),
            ])),
            Measurement.Difference difference => At(4, 1, sample => Differing(sample, difference)),
            Measurement.Histogram histogram => At(histogram.Scale.Bins, 1, sample => Binned(sample, histogram.Scale, input.Content.Code())),
            Measurement.Scope plot => (sample => sample.Target.Destination.Colored.Bind(written => Scoped(sample, Placed(plot.Kind, written, sample))),
                source => Plot(plot.Kind, source)),
            Measurement.ScopeCells cells => (sample => IO.lift(Plot(cells.Kind, sample.Target.Extent)).Bind(plot => ScopeCells(sample.Target, Placed(cells.Kind, plot, sample))), Fin.Succ),
            Measurement.Palette palette => At(palette.Size, 2, sample => Cluster(sample, palette.Size)),
            Measurement.Lighting lighting => At(Strip(int.Max(s_steepest + 1 + LuminanceBand.Ranks.Count, Clusters(lighting.PaletteSize)), 3),
                sample => Light(sample, lighting)),
            Measurement.Patches patches => At(patches.Placement.Chart.Columns, patches.Placement.Chart.Rows, sample => Patches(sample, patches.Placement)),
        };
        return Work.Transform(input, (input.Content, measurement),
            (scope, _, source, destination) =>
                from extent in source.Colored
                from region in IO.lift(Window(measurement.Region, extent))
                from within in measurement.Within.Traverse(scope.Image).As()
                from answered in encode(new Sample(new Target(scope, source, destination, extent), region, within, measured.Working, Stored(input)))
                select answered,
            (_, extent) => size(extent), cacheOutput: measurement is not Measurement.Histogram);

        static (Func<Sample, IO<Unit>>, Func<PixelExtent, Fin<PixelExtent>>) At(int width, int height, Func<Sample, IO<Unit>> encode)
            => (encode, _ => PixelExtent.Validated(width, height));

        static Imaging_measured Beyond(Sample sample, float low, float high) => sample.Read(imaging_reading.clipping) with { limits = new Vector2(low, high) };
    }

    private static (Picture Input, Measurement Measurement) Prepared(Picture.Measured measured)
        => (measured.Input, measured.Measurement) switch {
            (var input, Measurement.Difference difference) when Stored(input) != Stored(difference.Reference)
                => (Straight(input), difference with { Reference = Straight(difference.Reference) }),
            (var input, Measurement.Lighting measurement)
                => (input.Content.Code() is metal_pixel_alpha.straight ? new Picture.Positional(input, new PositionalOperation.Alpha(AlphaConvention.Associated)) : input, measurement),
            (var input, Measurement.Scope { Kind: VideoScope.Chromaticity { Signal.Transfer: not Transfer.Linear } color } scope)
                => (Straight(new Picture.Point(input, color.Signal.Decode)), scope with { Kind = Lit(color) }),
            (var input, Measurement.ScopeCells { Kind: VideoScope.Chromaticity { Signal.Transfer: not Transfer.Linear } color } scope)
                => (Straight(new Picture.Point(input, color.Signal.Decode)), scope with { Kind = Lit(color) }),
            var original => original,
        };

    private static VideoScope.Chromaticity Lit(VideoScope.Chromaticity scope) => scope with { Signal = ColorEncoding.Linear(scope.Signal.Gamut) };

    private static metal_pixel_alpha Held(bool stored) => stored ? metal_pixel_alpha.premultiplied : metal_pixel_alpha.straight;

    private static bool Stored(Picture input) => input.Content.Code() is metal_pixel_alpha.premultiplied;

    private static Picture Straight(Picture input) => Stored(input) ? new Picture.Positional(input, new PositionalOperation.Alpha(AlphaConvention.Straight)) : input;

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
            : IO.lift(PixelFrame.Row([Vector4.Zero], new PixelContent.Values())).Bind(scope.Table);

    private static Seq<(MPSImage Source, Rectangle Region, Point Place)> Tabled(Seq<MPSImage> totals) => totals.Map(static (total, index) => (total, s_texel, new Point(index, 0))).Strict();

    // --- [ANSWERS]

    private static IO<Unit> Answered(
        Sample sample, imaging_measurement_role role, Seq<Imaging_measured> rows, Func<PinnedMemory, imaging_measurement, imaging_measurement> asked,
        Option<MPSImage> reference = default, Option<MPSImage> quantities = default)
        => sample.Target.Scope.Record(nameof(Planners.imaging_measurement_plan), pins => asked(pins, Asked(pins, rows)), sample.Target.Extent, ((uint)role, sample.Target.Destination), [
            ((uint)imaging_measurement_role.picture, Some(sample.Target.Source)), ((uint)imaging_measurement_role.other, reference),
            ((uint)imaging_measurement_role.selection, sample.Within), ((uint)imaging_measurement_role.quantities, quantities),
        ]);

    private static unsafe imaging_measurement Asked(PinnedMemory pins, Seq<Imaging_measured> rows)
        => new() { rows = pins.Of<Imaging_measured>(rows.ToArray()), row_count = (nuint)rows.Count };

    private static IO<Unit> Quantified(Sample sample, Imaging_measured pixels, Option<MPSImage> reference = default)
        => Answered(sample, imaging_measurement_role.quantities, [pixels], static (_, asked) => asked, reference);

    private static IO<Unit> Single(Sample sample, Imaging_measured pixels)
        => Answered(sample, imaging_measurement_role.readings, [pixels], static (_, asked) => asked with { single = true.Flag });

    private static IO<Unit> Tabulate(Sample sample, Seq<Imaging_measured> rows, Option<MPSImage> reference = default)
        => Answered(sample, imaging_measurement_role.readings, rows, static (_, asked) => asked, reference);

    private static IO<Unit> Rank(Sample sample, Imaging_measured pixels, Seq<float> shares, Option<MPSImage> quantities = default)
        => Answered(sample, imaging_measurement_role.ranks, [pixels], (pins, asked) => Ranked(pins, asked, shares, imaging_ranks_order.first), quantities: quantities);

    private static unsafe imaging_measurement Ranked(PinnedMemory pins, imaging_measurement asked, Seq<float> shares, imaging_ranks_order order)
        => asked with {
            ranks = pins.Of<imaging_ranks>(new[] { new imaging_ranks { shares = pins.Of<float>(shares.ToArray()), count = (nuint)shares.Count, order = order } }),
        };

    // --- [LEVELS]

    private static IO<Unit> Described(Sample sample, Measurement.Statistics statistics) {
        (float darkest, float lightest) = ((float)statistics.Darkest, 1f - (float)statistics.Lightest);
        bool trimmed = (darkest, lightest) != (0f, 1f);
        return IO.lift(Fault.Unless(darkest <= lightest, ImagingReason.Range, (statistics.Darkest, statistics.Lightest))).Bind(_ => Answered(sample, imaging_measurement_role.readings, [
            sample.Colors with {
                measures = new imaging_measures { x = statistics.X, y = statistics.Y, z = statistics.Z, w = statistics.W },
                stops = statistics.Stops.Flag,
                center = Region(Rectangle.Inflate(sample.Region, -sample.Region.Width / 4, -sample.Region.Height / 4)),
                surround = (float)statistics.Centered,
                band = trimmed ? Measured_band.ranks : Measured_band.none,
                low_rank = 0,
                high_rank = 1,
                gain = statistics.Gain,
                ranged_power = statistics.LightPower,
                chroma_power = statistics.ChromaPower,
                offset = statistics.Offset,
            },
        ], (pins, asked) => trimmed ? Ranked(pins, asked, [darkest, lightest], imaging_ranks_order.ranged) : asked));
    }

    private static IO<Unit> Summarize(Sample sample, FrameStatistic statistic) {
        Imaging_measured pixels = (statistic.PerChannel ? sample.Colors : sample.Levels(imaging_measure.light)) with { stops = statistic.Logarithmic.Flag };
        return statistic.Quantile.Match(
            Some: rank => rank switch {
                0f => Column(Measured_column.least),
                1f => Column(Measured_column.greatest),
                _ => Rank(sample, pixels, [rank]),
            },
            None: () => Column(Measured_column.mean));

        IO<Unit> Column(Measured_column column) => Single(sample, pixels with { column = column });
    }

    private static unsafe IO<Unit> Toned(Sample sample, Measurement.Tones tones)
        => Answered(sample, imaging_measurement_role.tones, [sample.Levels(imaging_measure.light)], (pins, asked) => asked with {
            tiles = pins.Of<imaging_tiles>(new[] { new imaging_tiles { columns = (uint)tones.Grid.Width, rows = (uint)tones.Grid.Height, low = (float)tones.Low, high = (float)tones.High } }),
        });

    // --- [DIFFERENCE]

    private static IO<Unit> Differing(Sample sample, Measurement.Difference difference) {
        Target target = sample.Target;
        PixelExtent analysis = difference.Analysis.Map(target.Extent.Fitted).IfNone(target.Extent);
        int width = int.Max(1, int.CreateSaturating(double.Round(difference.Window.Pixels(analysis), MidpointRounding.ToEven)));
        Imaging_measured error = sample.Read(imaging_reading.difference);
        return (
            from reference in target.Read(difference.Reference)
            from area in IO.lift(Window(difference.Interior, analysis))
            from bounded in IO.lift(Fault.Unless(width <= TexturePool.MaximumExtent, MetalReason.Oversize, width))
            from values in target.Scratch
            from sampled in Quantified(sample.Into(values), error, Some(reference))
            from quantile in target.Scope.Scratch(Texel)
            from ranked in Rank(sample.Into(quantile), error, [(float)difference.Quantile], Some<MPSImage>(values))
            from table in target.Scope.Scratch(Strip(Columns, 2))
            from tabled in Tabulate(sample.Into(table), [error, error with { reading = imaging_reading.errors }], Some(reference))
            from scaled in Filtering.Bilinear(target.Scope, values, analysis)
            let taps = Enumerable.Repeat(1f / width, width).ToImmutableArray()
            from across in width is 1 ? IO.pure(scaled) : Weighed(target.Scope, analysis, new ImageFilter.Correlation(width, 1, taps, WrapMode.Clamp), scaled)
            from boxed in width is 1 ? IO.pure(across) : Weighed(target.Scope, analysis, new ImageFilter.Correlation(1, width, taps, WrapMode.Clamp), across)
            from hotspot in target.Scope.Scratch(Texel)
            from found in Single(new Sample(new Target(target.Scope, boxed, hotspot, analysis), area, None, sample.Working, Stored: true),
                Colors(area, None, stored: true) with { column = Measured_column.peak })
            from placed in target.Scope.Copy(target.Destination, [
                (hotspot, s_texel, Point.Empty), (quantile, s_texel, new Point(1, 0)),
                (table, s_texel with { X = (int)Measured_column.mean }, new Point(2, 0)), (table, new Rectangle((int)Measured_column.greatest, 1, 1, 1), new Point(3, 0)),
            ])
            select placed).Bracket();
    }

    private static IO<MPSImage> Weighed(CommandScope scope, PixelExtent extent, ImageFilter.Correlation kernel, MPSImage source)
        => from answer in scope.Scratch(extent)
           from weighed in Filtering.Correlate(new Target(scope, source, answer, extent), [kernel], imaging_correlation_joining.sum)
           select (MPSImage)answer;

    // --- [SCOPES]

    private static imaging_scope Placed(VideoScope kind, PixelExtent plot, Sample sample) {
        imaging_scope scope = new() {
            columns = (uint)plot.Width, rows = (uint)plot.Height, planes = (uint)kind.Planes,
            pixels = Colors(sample.Region, kind is VideoScope.Waveform ? Some(sample.Working) : None, sample.Stored),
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

    private static IO<Unit> Binned(Sample sample, HistogramScale scale, metal_pixel_alpha alpha)
        => sample.Target.Scope.Stream.Histogram(sample.Target.Destination, scale).Bind(counts => Tallied(sample, new() {
            kind = imaging_scope_kind.histogram, columns = (uint)scale.Bins, rows = 1, planes = HistogramScale.Planes, pixels = sample.Colors with { alpha = alpha },
            levels = new() { stops = true.Flag, start = scale.LowerBound(scale.Below), bins = scale.BinsPerStop, toe = scale.Below / scale.BinsPerStop },
        }, counts)).Bracket();

    private static IO<Unit> Scoped(Sample sample, imaging_scope scope)
        => sample.Target.Scope.Rented((nuint)scope.columns * scope.rows * scope.planes * sizeof(uint)).Bind(counts => Tallied(sample, scope, counts)).Bracket();

    private static unsafe IO<Unit> Tallied(Sample sample, imaging_scope scope, IMTLBuffer counts)
        => from tallied in sample.Target.Scope.Record([
               new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_measurement_plan)), pins => (nint)pins.Of<imaging_measurement>(new[] {
                   Asked(pins, [scope.pixels]) with { scope = pins.Of<imaging_scope_view>(new[] { new imaging_scope_view { drawing = new imaging_scope_drawing { scope = scope } } }) },
               }), sample.Target.Extent, [
                   new PlannedResource((uint)imaging_measurement_role.picture, Some<IMTLResource>(sample.Target.Source.Texture), Filled: true),
                   .. sample.Within.Map(static within => new PlannedResource((uint)imaging_measurement_role.selection, Some<IMTLResource>(within.Texture), Filled: true)).ToSeq(),
                   new PlannedResource((uint)imaging_measurement_role.tallies, Some<IMTLResource>(counts), Filled: false),
               ]) { Wanted = 1UL << (int)imaging_measurement_role.tallies },
           ], scope.kind)
           from written in sample.Target.Scope.Dispatch(KernelRecord.Of(scope).Called(ShaderFunction.ImagingScopeTallies) with { Buffers = [new BufferRange(counts)] }, sample.Target.Destination, [])
           select written;

    private static IO<Unit> ScopeCells(Target target, imaging_scope scope)
        => IO.lift(Fault.Unless((long)scope.columns * scope.rows < 1 << 24, MetalReason.Oversize, (scope.columns, scope.rows)))
            .Bind(_ => target.Dispatch(KernelRecord.Of(scope).Called(ShaderFunction.ImagingScopeCells), [target.Source]));

    // --- [PALETTES]

    private static unsafe IO<Unit> Cluster(Sample sample, int count)
        => Answered(sample, imaging_measurement_role.palette, [Colors(sample.Region, None, sample.Stored)], (pins, asked) => asked with {
            palette = pins.Of<imaging_palette>(new[] { new imaging_palette { count = (uint)count, turns = PaletteTurns } }),
        });

    // --- [LIGHTING]

    private static int Clusters(int size) => int.Max(size, 1);

    private static IO<Unit> Light(Sample seen, Measurement.Lighting lighting) {
        Target target = seen.Target;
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
            from values in target.Scope.Scratch(bound)
            from ranks in target.Scope.Scratch(Strip(LuminanceBand.Ranks.Count, 1))
            from steepest in target.Scope.Scratch(Bounds)
            from palette in target.Scope.Scratch(Strip(clusters, 2))
            let whole = new Sample(new Target(target.Scope, sample, ranks, bound), subject, None, seen.Working, Stored: false)
            from prepared in Filtering.Bilinear(target.Scope, target.Source, bound)
                .Bind(scaled => Quantified(whole with { Target = new Target(target.Scope, scaled, sample, bound) }, Colors(frame, seen.Working, seen.Stored))).Bracket()
            from leveled in target.Scope.Dispatch(KernelRecord.Of(new Lighting_levels { weights = seen.Working.Luminance, floor = FrameStatistic.Floor }), levels, [sample])
            from across in Weighed(target.Scope, bound, s_across, levels)
            from down in Weighed(target.Scope, bound, s_down, levels)
            from turned in target.Scope.Dispatch(KernelRecord.Of(new Lighting_gradients()), values, [levels, across, down])
            from momentsTotal in Totaled(target.Scope, values, subject)
            from sloped in target.Scope.Dispatch(KernelRecord.Of(new Lighting_gradients { steepest = true.Flag }), values, [levels, across, down])
            from bounds in use(() => new MPSImageStatisticsMinAndMax(target.Scope.Renderer.Device) { EdgeMode = MPSImageEdgeMode.Zero, ClipRectSource = Clipped(subject) })
            from extreme in target.Scope.Encode(bounds, values, steepest)
            from ranked in Rank(whole, whole.Levels(imaging_measure.light), LuminanceBand.Ranks)
            from areaTotals in areas.MapM(region => Totaled(target.Scope, levels, region))
            from bandTotals in LuminanceBand.Items.MapM(band =>
                target.Scope.Dispatch(
                    KernelRecord.Of(new Lighting_band {
                        floor = FrameStatistic.Floor, low = LuminanceBand.Places[band.Low], high = LuminanceBand.Places[band.High], centroid = band.Centroid.Flag, excess = band.Excess.Flag,
                    }),
                    values, [sample, levels, ranks])
                    .Bind(_ => Totaled(target.Scope, values, subject)))
            from logged in Quantified(whole.Into(values), whole.Levels(imaging_measure.light) with { stops = true.Flag })
            from logTotal in Totaled(target.Scope, values, subject)
            from clustered in Cluster(whole.Into(palette), clusters)
            from placed in target.Scope.Copy(target.Destination, [
                .. Tabled(momentsTotal.Cons(areaTotals + bandTotals).Add(logTotal)), (steepest, new Rectangle(1, 0, 1, 1), new Point(s_steepest, 0)),
                (ranks, new Rectangle(0, 0, LuminanceBand.Ranks.Count, 1), new Point(s_steepest + 1, 0)), (palette, new Rectangle(0, 0, clusters, 2), new Point(0, 1)),
            ])
            select placed).Bracket();

        Rectangle Inset(float share) => bound.Pixels(new UnitRect(UnitPoint.Clamped(new Vector2(share)), UnitPoint.Clamped(new Vector2(1f - share))));
    }

    // --- [CHARTS]

    private static unsafe IO<Unit> Patches(Sample sample, ChartPlacement placement) {
        FrameQuad quad = placement.Quad;
        ColorChart chart = placement.Chart;
        Vector2 sides = new(
            (Vector2.Distance(quad.TopLeft, quad.TopRight) + Vector2.Distance(quad.BottomLeft, quad.BottomRight)) / 2f,
            (Vector2.Distance(quad.TopLeft, quad.BottomLeft) + Vector2.Distance(quad.TopRight, quad.BottomRight)) / 2f);
        return (
            from finite in IO.lift(Fault.Unless(sides.X is > 0f and < float.PositiveInfinity && sides.Y is > 0f and < float.PositiveInfinity, ImagingReason.Range, sides))
            let taps = Vector2.Max(Vector2.One, Vector2.Round(placement.Footprint * sides / new Vector2(chart.Columns, chart.Rows), MidpointRounding.ToEven))
            from sized in IO.lift(Fault.Unless((double)taps.X <= int.MaxValue && (double)taps.Y <= int.MaxValue, MetalReason.Oversize, taps))
            from viewed in placement.Panorama.Match(Some: held => Viewed(sample, held.View, held.Lens), None: () => IO.pure(sample))
            from read in Answered(viewed, imaging_measurement_role.patches, [Colors(viewed.Region, None, viewed.Stored)], (pins, asked) => asked with {
                patches = pins.Of<imaging_patches>(new[] {
                    new imaging_patches {
                        homography = quad.Homography, columns = (uint)chart.Columns, rows = (uint)chart.Rows, taps_across = (int)taps.X, taps_down = (int)taps.Y, sides = sides,
                    },
                }),
            })
            select read).Bracket();
    }

    private static IO<Sample> Viewed(Sample sample, PanoramaView taken, Projection.Rectilinear lens) {
        Target target = sample.Target;
        Projection.Equirectangular panorama = new(target.Extent);
        return from view in target.Scope.Scratch(lens.Extent)
               from warped in WarpMaps.Drawn(target.Scope, target.Source, view, new Warp(new WarpMap.Lens(lens, panorama, taken.Rotation)) {
                   Sampler = new(Sampling.Nearest, panorama.Wrap.Across, panorama.Wrap.Down),
               })
               select sample with { Target = target with { Source = view, Extent = lens.Extent }, Region = Whole(lens.Extent), Within = None };
    }

    // --- [READ_BACKS]

    internal static unsafe Seq<ReadOnlyMemory<uint>> Histogram(IMTLBuffer source, HistogramScale scale) {
        uint[] counts = new ReadOnlySpan<uint>((void*)source.Contents, scale.Bins * HistogramScale.Planes).ToArray();
        return toSeq(Range(0, HistogramScale.Planes)).Map(plane => (ReadOnlyMemory<uint>)counts.AsMemory(plane * scale.Bins, scale.Bins)).Strict();
    }

    internal static Fin<object> Read(Picture.Measured measured, ReadOnlyMemory2D<Vector4> texels) {
        return measured.Measurement switch {
            Measurement.Statistics statistics => Answered(statistics, Described(texels.Span.GetRowSpan(0), statistics)),
            Measurement.Luminance luminance => Answered(luminance, Counted(texels.Span[0, 0], luminance.Statistic)),
            Measurement.Percentiles percentiles => Answered(percentiles, Counted(texels.Span[0, 0], percentiles.Shares)
                .Map(_ => toSeq(texels.Span.GetRowSpan(0).ToArray()).Map(static level => level.X).Strict())),
            Measurement.Tones tones => Answered(tones, Fin.Succ(new ReadOnlyMemory2D<Option<LevelRange>>(
                [.. texels.Span.ToArray().Cast<Vector4>().Select(static cell => cell.W > 0f ? Some(new LevelRange(cell.X, cell.Y)) : None)], texels.Height, texels.Width))),
            Measurement.Clipping clipping => Answered(clipping, Fin.Succ(new ClippedPixels(
                Cell(texels, 0, Measured_column.mean), Cell(texels, 1, Measured_column.mean), Cell(texels, 2, Measured_column.mean)) {
                Count = (int)Cell(texels, 0, Measured_column.amount).Y,
            })),
            Measurement.Difference difference => Answered(difference, Counted(texels.Span[0, 0], difference.Reference).Map(hotspot => Differing(hotspot, texels.Span.GetRowSpan(0)))),
            Measurement.Histogram histogram => Fin.Fail<object>(Fault.Of(ImagingReason.Unsupported, histogram.Scale)),
            Measurement.Scope scope => Answered(scope, Planes(texels, scope.Kind.Planes)),
            Measurement.ScopeCells cells => Answered(cells, PixelExtent.Validated(texels.Width, texels.Height).Bind(source => Plot(cells.Kind, source)).Map(plot => new ScopeCells(plot, texels))),
            Measurement.Palette palette => Answered(palette, Palette.Of(toSeq(Range(0, texels.Width)).Map(at => (Light: texels.Span[0, at], Place: texels.Span[1, at].AsVector2())).Map(found =>
                new PaletteColor(new Unicolour(measured.Working.Configuration, ColourSpace.RgbLinear, found.Light.X, found.Light.Y, found.Light.Z), found.Light.W) {
                    Place = Some(found.Place),
                })).Map(static found => found.Joined())),
            Measurement.Lighting lighting => Answered(lighting, Lit(texels, measured.Working, Clusters(lighting.PaletteSize))),
            Measurement.Patches patches => Answered(patches, toSeq(texels.Span.ToArray().Cast<Vector4>())
                .Map((texel, patch) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, patches.Placement.Chart.D50.Count, patch).Map(_ => texel.AsVector3()))
                .Traverse(identity).As()
                .Bind(colors => ChartSamples.Validated(patches.Placement.Chart, measured.Working, colors))),
        };

        static Fin<object> Answered<T>(IMeasurement<T> _, Fin<T> value) where T : notnull => value.Map(static object (held) => held);
    }

    private static Fin<PixelStatistics> Described(ReadOnlySpan<Vector4> row, Measurement.Statistics statistics) {
        (Vector4 amount, Vector4 place) = (row[(int)Measured_column.amount], row[(int)Measured_column.place]);
        Vector4 middle = new(statistics.Stops ? float.Log2(Metering.MiddleGray) : 0f);
        PixelStatistics found = new(
            row[(int)Measured_column.mean] - middle, row[(int)Measured_column.deviation], row[(int)Measured_column.least] - middle, row[(int)Measured_column.greatest] - middle) {
            Count = (int)amount.Y,
            Share = Fraction.Clamped(amount.Z),
            Place = UnitPoint.Clamped(place.AsVector2()),
            Spread = new Vector2(place.Z, place.W),
            Peak = UnitPoint.Clamped(row[(int)Measured_column.peak].AsVector2()),
        };
        return Fault.Unless(amount.X > 0f, ImagingReason.NoSamples, statistics).Map(_ => found);
    }

    private static PictureDifference Differing(Vector4 hotspot, ReadOnlySpan<Vector4> row) {
        (Vector4 mean, float peak) = (row[2], float.Max(1f, row[3].W));
        return new PictureDifference(hotspot.Z > 0f ? UnitPoint.Clamped(hotspot.AsVector2()) : UnitPoint.Center, hotspot.Z, row[1].X, mean.Y / 3f) {
            Psnr = 10d * double.Log10(3d * peak * peak / mean.Z),
            Nrmse = mean.W > 0f ? Some(double.Sqrt(mean.Z / (double)mean.W)) : None,
        };
    }

    private static Fin<Vector4> Counted(Vector4 texel, object subject) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, subject).Map(_ => texel);

    private static Vector4 Cell(ReadOnlyMemory2D<Vector4> texels, int row, Measured_column column) => texels.Span[row, (int)column];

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
