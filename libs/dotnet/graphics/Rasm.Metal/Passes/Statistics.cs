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

    private const uint PaletteTurns = 20;
    private const int Columns = (int)InternalMetalTypes.measured_columns;

    private static readonly Rectangle s_texel = new(0, 0, 1, 1);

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
            Measurement.Lighting lighting => Tables(lighting).Map(static table => table.Area).Aggregate(Rectangle.Union) switch {
                var sheet => At(sheet.Width, sheet.Height, sample => Light(sample, lighting)),
            },
            Measurement.Noise noise => (sample => Profiled(sample, noise), source => Window(noise.Region, source).Bind(region => PixelExtent.Validated(1 + Sizes(noise, region.Size), 1))),
            Measurement.Patches patches => At(patches.Placement.Chart.Columns, patches.Placement.Chart.Rows, sample => Patches(sample, patches.Placement)),
        };
        return Work.Transform(input, (input.Content, measurement),
            (scope, _, source, destination) =>
                from extent in source.Colored
                from region in IO.lift(Window(measurement.Region, extent))
                from within in measurement.Within.Traverse(scope.Image).As()
                from answered in encode(new Sample(new Target(scope, source, destination, extent), region, within, measured.Working, Stored(input)))
                select answered,
            (_, extent) => size(extent), stable: measurement is not Measurement.Lighting { Clip.IsSome: true }, cacheOutput: measurement is not Measurement.Histogram);

        static (Func<Sample, IO<Unit>>, Func<PixelExtent, Fin<PixelExtent>>) At(int width, int height, Func<Sample, IO<Unit>> encode)
            => (encode, _ => PixelExtent.Validated(width, height));

        static Imaging_measured Beyond(Sample sample, float low, float high) => sample.Read(imaging_reading.clipping) with { limits = new Vector2(low, high) };
    }

    private static (Picture Input, Measurement Measurement) Prepared(Picture.Measured measured)
        => (measured.Input, measured.Measurement) switch {
            (var input, Measurement.Difference difference) when Stored(input) != Stored(difference.Reference)
                => (Straight(input), difference with { Reference = Straight(difference.Reference) }),
            (var input, Measurement.Lighting or Measurement.Noise)
                => (input.Content.Code() is metal_pixel_alpha.straight ? new Picture.Positional(input, new PositionalOperation.Alpha(AlphaConvention.Associated)) : input, measured.Measurement),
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

    // --- [ANSWERS]

    private static IO<Unit> Answered(
        Sample sample, imaging_measurement_role role, Seq<Imaging_measured> rows, Func<PinnedMemory, imaging_measurement, imaging_measurement> asked,
        Option<MPSImage> reference = default, Option<MPSImage> quantities = default)
        => sample.Target.Scope.Record(nameof(Planners.imaging_measurement_plan), pins => asked(pins, Asked(pins, rows)), (role, sample.Target.Destination), [
            (imaging_measurement_role.picture, sample.Target.Source), (imaging_measurement_role.other, reference),
            (imaging_measurement_role.selection, sample.Within), (imaging_measurement_role.quantities, quantities),
        ], size: sample.Target.Extent);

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
        => from tallied in sample.Target.Scope.Record(nameof(Planners.imaging_measurement_plan), pins => Asked(pins, [scope.pixels]) with {
            scope = pins.Of<imaging_scope_view>(new[] { new imaging_scope_view { drawing = new imaging_scope_drawing { scope = scope } } }),
        }, sample.Target.Extent, [(imaging_measurement_role.tallies, new PlannedSource(counts))], [
               (imaging_measurement_role.picture, sample.Target.Source), (imaging_measurement_role.selection, sample.Within),
           ])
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

    private static Seq<(imaging_light_role Role, Rectangle Area)> Tables(Measurement.Lighting lighting)
        => Seq(
                (Role: imaging_light_role.readings, Area: new Rectangle(0, 0, Columns, (int)imaging_light_row.count)),
                (imaging_light_role.facings, new Rectangle(0, (int)imaging_light_row.count, NativeMethods.imaging_light_facing_side, NativeMethods.imaging_light_facing_side)))
            .Take(lighting.Shaped ? 2 : 1);

    private static imaging_lighting Parameters(Measurement.Lighting lighting, Gamut working)
        => new() {
            light = Weights(working), to_xyz = working.ToXyz.Packed(), view = lighting.Camera.Map(static camera => camera.Metric()).IfNone(default(shading_camera_view)),
            likeness = lighting.Likeness, height = (float)lighting.Height.Radians,
            elapsed = lighting.Clip.Map(static clip => (float)clip.Interval.TotalSeconds).IfNone(0f), settling = lighting.Clip.Map(static clip => (float)clip.Settling.TotalSeconds).IfNone(0f),
        };

    private static IO<Unit> Light(Sample sample, Measurement.Lighting lighting) {
        Target target = sample.Target;
        return (
            from seen in IO.lift(Fault.Unless(lighting.Depth.IsNone || lighting.Camera.IsSome, ImagingReason.Missing, nameof(lighting.Camera)))
            from subject in sample.Within.Traverse(within => Filtering.Bilinear(target.Scope, within, target.Extent)).As()
            from tables in Tables(lighting).MapM(table =>
                target.Scope.Scratch(Strip(table.Area.Width, table.Area.Height)).Map(image => (table.Role, table.Area, Image: (MPSImage)image)))
            from read in target.Scope.Record(nameof(NativeMethods.imaging_lighting_plan), _ => Parameters(lighting, sample.Working) with { region = Region(sample.Region) }, target.Extent,
                tables.Map(static table => (table.Role, new PlannedSource(table.Image))), [
                    (imaging_light_role.normals, lighting.Normals), (imaging_light_role.depth, lighting.Depth), (imaging_light_role.scene, target.Source),
                    (imaging_light_role.present, lighting.Present), (imaging_light_role.subject, subject),
                ], keeps: lighting.Clip.Map(_ => (object)(typeof(Measurement.Lighting), lighting.Shaped)))
            from placed in target.Scope.Copy(target.Destination, tables.Map(static table => (table.Image, new Rectangle(Point.Empty, table.Area.Size), table.Area.Location)))
            select placed).Bracket();
    }

    // --- [NOISE]

    [Description("Sizes of grain a part of a picture holds, until one texel is left")]
    private static int Sizes(Measurement.Noise noise, Size part) => int.Min(noise.Levels, 1 + BitOperations.Log2((2u * (uint)int.Max(part.Width, part.Height)) - 1u));

    private static IO<Unit> Profiled(Sample sample, Measurement.Noise noise)
        => (from alike in IO.lift(Fault.Unless(sample.Within.IsNone, ImagingReason.Unsupported, (noise.GetType(), nameof(noise.Within))))
            from extent in IO.lift(PixelExtent.Validated(sample.Region.Width, sample.Region.Height))
            from part in extent == sample.Target.Extent ? IO.pure(sample.Target.Source)
                : from cut in sample.Target.Scope.Scratch(extent, format: sample.Target.Source.FeatureChannelFormat)
                  from copied in sample.Target.Scope.Copy(cut, [(sample.Target.Source, sample.Region, Point.Empty)])
                  select (MPSImage)cut
            from measured in Restoration.Profiled(sample.Target with { Source = part, Extent = extent }, new ImageFilter.NoiseReduction(1f, 1f, Sizes(noise, sample.Region.Size)) {
                SmoothShare = (float)noise.Smooth, Clipping = noise.Clipping,
            })
            select measured).Bracket();

    private static Fin<NoiseProfile> Profiled(ReadOnlySpan<Vector4> row, Measurement.Noise noise) {
        Seq<NoisePower> sizes = toSeq(row[1..].ToArray()).Map(static power => new NoisePower(power.X, power.Y)).Strict();
        NoiseProfile found = new(row[0].X, row[0].Y) { Sizes = sizes };
        return Fault.Unless(found.Shot > 0f, ImagingReason.NoSamples, noise).Map(_ => found);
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
            Measurement.Lighting lighting => Answered(lighting, Answer(Lit(texels, lighting, measured.Working), measured.Working)),
            Measurement.Noise noise => Answered(noise, Profiled(texels.Span.GetRowSpan(0), noise)),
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

    private static unsafe imaging_light Lit(ReadOnlyMemory2D<Vector4> texels, Measurement.Lighting lighting, Gamut working) {
        using PinnedMemory pins = new();
        Seq<nint> tables = Tables(lighting).Map(table =>
            (nint)pins.Of<Vector4>(texels.Slice(table.Area.Y, table.Area.X, table.Area.Height, table.Area.Width).Span.ToArray().Cast<Vector4>().ToArray())).Strict();
        imaging_lighting asked = Parameters(lighting, working);
        imaging_light light = default;
        NativeMethods.imaging_light_read(&asked, (float*)tables[0], (float*)tables.Skip(1).Head.IfNone(0), &light);
        return light;
    }

    private static Fin<MeasuredLighting> Answer(imaging_light light, Gamut working)
        => light.found is 0u
            ? Fault.Of(ImagingReason.NoSamples, working)
            : new MeasuredLighting {
                Direction = light.direction, TurnSpread = UnitsNet.Angle.FromRadians((double)light.turn_spread), HeightSpread = UnitsNet.Angle.FromRadians((double)light.height_spread),
                AngularRadius = UnitsNet.Angle.FromRadians((double)light.angular_radius), SizeSpread = UnitsNet.Angle.FromRadians((double)light.size_spread),
                Lamp = light.lamp, Surround = light.surround, Key = light.key, Fill = light.fill, Ambient = light.ambient, Rim = light.rim != Vector3.Zero ? Some(light.rim) : None,
                Temperature = light.temperature > 0f ? Some(new Temperature(light.temperature, light.tint)) : None, ColorGap = light.color_gap,
                Ratio = light.ratio, Range = light.range, Exposure = light.exposure, Mean = light.mean, Split = light.split, Backlight = light.backlight, Steepest = light.steepest,
                Style = light.style switch {
                    imaging_light_style.low_key => LightingStyle.LowKey,
                    imaging_light_style.middle_key => LightingStyle.MiddleKey,
                    imaging_light_style.high_key => LightingStyle.HighKey,
                },
            };
}
