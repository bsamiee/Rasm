using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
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
    private sealed record Sample(PlannedSource Picture, shading_color_alpha Alpha, Gamut Working) {
        internal Option<Picture> Within { get; init; }
        internal Rectangle Region { get; init; }
        internal imaging_measured Colors => Statistics.Colors(Region, Working, Alpha);

        internal imaging_measured Levels(PixelMeasure ranged)
            => Pixels(imaging_reading.measures, Region, ranged, Working, Alpha) with {
                measures = new imaging_measures { x = ranged, y = PixelMeasure.Peak, z = PixelMeasure.Least, w = PixelMeasure.Spread },
            };

        internal imaging_measured Read(imaging_reading reading) => Pixels(reading, Region, PixelMeasure.Peak, None, Alpha);

        internal unsafe PlannedOperation Clustered(PaletteClustering clustering, imaging_measurement_role role) {
            bool entries = role is imaging_measurement_role.entries;
            return Asked([role], [Statistics.Colors(Region, alpha: Alpha) with { coverage = entries.Flag }], (pins, asked) => asked with {
                palette = pins.Of<imaging_palette>(new imaging_palette {
                    count = (uint)clustering.Count, turns = clustering.Iterations, perceived = clustering.OklabSource.IsSome.Flag,
                    gamut = clustering.OklabSource.Map(static gamut => gamut.Parameters()).IfNone(default(shading_color_gamut)),
                }),
                samples = clustering.MaximumSamples.IfNone(() => entries ? uint.CreateSaturating(64L * clustering.Count) : 0u),
            });
        }

        internal unsafe PlannedOperation Asked(
            Seq<imaging_measurement_role> written, Seq<imaging_measured> rows, Func<PinnedMemory, imaging_measurement, imaging_measurement>? asked = null, Option<Picture> other = default)
            => PlannedOperation.Of(nameof(Planners.imaging_measurement_plan), pins => {
                imaging_measurement stated = new() { rows = pins.Of<imaging_measured>(rows.ToArray()), row_count = (nuint)rows.Count };
                return asked is null ? stated : asked(pins, stated);
            }, written, [(imaging_measurement_role.picture, Picture), (imaging_measurement_role.other, other), (imaging_measurement_role.selection, Within)]) with { Resizes = true };
    }

    // --- [PIXELS]

    internal static shading_sample_region Region(Rectangle region) => new() { left = region.Left, top = region.Top, right = region.Right, bottom = region.Bottom };

    private static Fin<Rectangle> Window(UnitRect area, PixelExtent extent)
        => extent.Pixels(area) switch {
            { Width: > 0, Height: > 0 } window => window,
            var empty => Fault.Of(ImagingReason.NoSamples, empty),
        };

    private static imaging_measured Pixels(imaging_reading reading, Rectangle region, PixelMeasure ranged, Option<Gamut> working, shading_color_alpha alpha)
        => new() {
            reading = reading, ranged = ranged, alpha = alpha, region = Region(region), floor = FrameStatistic.Floor,
            light = working.Map(static held => held.Weights).IfNone(default(imaging_light_weights)),
        };

    private static imaging_measured Colors(Rectangle region = default, Option<Gamut> working = default, shading_color_alpha alpha = shading_color_alpha.premultiplied) {
        PixelMeasure ranged = working.IsSome ? PixelMeasure.Light : PixelMeasure.Peak;
        return Pixels(imaging_reading.measures, region, ranged, working, alpha) with {
            measures = new imaging_measures { x = PixelMeasure.Red, y = PixelMeasure.Green, z = PixelMeasure.Blue, w = ranged },
        };
    }

    internal static unsafe PlannedOperation Lanes(Picture input, imaging_measurement_role role, Option<imaging_running_sum> sum = default)
        => new Sample(input, shading_color_alpha.premultiplied, Gamut.StandardRgb).Asked([role], [
            Colors() with {
                alpha = shading_color_alpha.opaque, light = new imaging_light_weights { rgb = new Vector3(1f / 3f) },
                measures = new imaging_measures { x = PixelMeasure.Red, y = PixelMeasure.Green, z = PixelMeasure.Blue, w = PixelMeasure.Light },
            },
        ], (pins, asked) => asked with { sum = pins.Of(sum.ToNullable()) });

    internal static IO<MPSImage> Reduced(CommandScope scope, MPSImage input, PixelExtent size, PaletteClustering clustering)
        => from strip in IO.lift(PixelExtent.Validated(clustering.Count, 1))
           from entries in scope.Scratch(strip)
           let sample = new Sample(input, shading_color_alpha.premultiplied, clustering.OklabSource.IfNone(Gamut.StandardRgb))
           from found in scope.Record(sample.Clustered(clustering, imaging_measurement_role.entries), size, entries)
           select (MPSImage)entries;

    // --- [WORK]

    internal static Work Plan(Picture.Measured measured) {
        (Picture input, Measurement measurement) = Prepared(measured);
        return measurement switch {
            Measurement.Difference difference => Over(difference, Differing, static (_, _) => PixelExtent.Validated(4, 1)),
            Measurement.Histogram histogram => Over(histogram, Binned, static (held, _) => PixelExtent.Validated(held.Scale.Bins, 1), cached: false),
            Measurement.Lighting lighting => Over(lighting, Light, static (held, _) => Tables(held).Map(static table => table.Area).Aggregate(Rectangle.Union) switch {
                var sheet => PixelExtent.Validated(sheet.Width, sheet.Height),
            }, stable: lighting.Clip.IsNone),
            Measurement.Noise noise => Over(noise, Profiled, static (held, source) => Window(held.Region, source).Bind(region => PixelExtent.Validated(1 + Sizes(held, region.Size), 1))),
            Measurement.Patches { Placement: { Panorama.IsSome: true, Chart: var chart } } patches => Over(patches, Viewed, (_, _) => PixelExtent.Validated(chart.Columns, chart.Rows)),
            Measurement.Statistics or Measurement.Percentiles or Measurement.Luminance or Measurement.Tones or Measurement.Clipping or Measurement.Scope or Measurement.ScopeCells or Measurement.Palette or Measurement.Patches => Work.Operation((input.Content, Input: input, Measurement: measurement, measured.Working), input, static (held, size, _) =>
                Window(held.Measurement.Region, size).Bind(region => Stated(new Sample(held.Input, held.Content.Code(), held.Working) { Within = held.Measurement.Within, Region = region }, held.Measurement, size)),
                stable: measurement is not (Measurement.Statistics { Steady.IsSome: true } or Measurement.Luminance { Steady.IsSome: true })),
        };

        Work Over<T>(T asked, Func<CommandScope, T, Sample, (MPSImage Image, PixelExtent Size), MPSImage, IO<Unit>> encode, Func<T, PixelExtent, Fin<PixelExtent>> size, bool stable = true, bool cached = true) where T : Measurement
            => Work.Transform(input, (input.Content, Measurement: asked, measured.Working), (scope, held, source, destination) =>
                (from extent in IO.lift(source.Dimensions)
                 from region in IO.lift(Window(held.Measurement.Region, extent))
                 from encoded in encode(scope, held.Measurement, new Sample(source, held.Content.Code(), held.Working) { Within = held.Measurement.Within, Region = region }, (source, extent), destination)
                 select encoded).Bracket(), (held, extent) => size(held.Measurement, extent), stable, cached);
    }

    private static (Picture Input, Measurement Measurement) Prepared(Picture.Measured measured)
        => (measured.Input, measured.Measurement) switch {
            (var input, Measurement.Difference difference) when input.Content.Code() != difference.Reference.Content.Code()
                => (Straight(input), difference with { Reference = Straight(difference.Reference) }),
            (var input, Measurement.Lighting or Measurement.Noise)
                => (input.Content.Code() is shading_color_alpha.straight ? new Picture.Positional(input, new PositionalOperation.AlphaConversion(AlphaConvention.Associated)) : input, measured.Measurement),
            (var input, Measurement.Scope { Kind: VideoScope.Chromaticity { Signal.Transfer: not Transfer.Linear } color } scope)
                => (Straight(new Picture.Transformed(input, color.Signal.Decode)), scope with { Kind = Lit(color) }),
            (var input, Measurement.ScopeCells { Kind: VideoScope.Chromaticity { Signal.Transfer: not Transfer.Linear } color } scope)
                => (Straight(new Picture.Transformed(input, color.Signal.Decode)), scope with { Kind = Lit(color) }),
            var original => original,
        };

    private static VideoScope.Chromaticity Lit(VideoScope.Chromaticity scope) => scope with { Signal = ColorEncoding.Linear(scope.Signal.Gamut) };

    private static Picture Straight(Picture input)
        => input.Content.Code() is shading_color_alpha.straight ? input : new Picture.Positional(input, new PositionalOperation.AlphaConversion(AlphaConvention.Straight));

    // --- [ANSWERS]

    private static unsafe Fin<PlannedOperation> Stated(Sample sample, Measurement measurement, PixelExtent size) {
        return measurement switch {
            Measurement.Statistics statistics => Described(sample, statistics),
            Measurement.Luminance { Statistic: var statistic } luminance => Summarized(sample, (statistic.PerChannel ? sample.Colors : sample.Levels(PixelMeasure.Light)) with { stops = statistic.Logarithmic.Flag }, luminance),
            Measurement.Percentiles percentiles => Ranked(sample, sample.Levels(percentiles.Measure), percentiles.Shares.Map(static share => (float)share).Strict()),
            Measurement.Tones tones => sample.Asked([imaging_measurement_role.tones], [sample.Levels(PixelMeasure.Light)], (pins, asked) => asked with {
                tiles = pins.Of<imaging_tiles>(new imaging_tiles { columns = (uint)tones.Grid.Width, rows = (uint)tones.Grid.Height, low = (float)tones.Low, high = (float)tones.High }),
            }),
            Measurement.Clipping { Levels: var levels } => sample.Asked([imaging_measurement_role.readings], [
                Beyond(levels.Low, float.PositiveInfinity), Beyond(float.NegativeInfinity, levels.High), Beyond(levels.Low, levels.High),
            ]),
            Measurement.Scope plot => Plot(plot.Kind, size).Map(drawn => Counted(sample, Placed(plot.Kind, drawn, sample), imaging_measurement_role.counts)),
            Measurement.ScopeCells cells => from drawn in Plot(cells.Kind, size)
                                            from fits in Fault.Unless((long)drawn.Width * drawn.Height < 1 << 24, MetalReason.Oversize, drawn)
                                            select Counted(sample, Placed(cells.Kind, drawn, sample), imaging_measurement_role.cells),
            Measurement.Palette palette => sample.Clustered(palette.Clustering, imaging_measurement_role.palette),
            Measurement.Patches patches => Patched(sample, patches.Placement),
            Measurement.Difference or Measurement.Histogram or Measurement.Lighting or Measurement.Noise => Fault.Of(ImagingReason.Unsupported, measurement.GetType()),
        };

        imaging_measured Beyond(float low, float high) => sample.Read(imaging_reading.clipping) with { limits = new Vector2(low, high) };
    }

    private static PlannedOperation Ranked(Sample sample, imaging_measured pixels, Seq<float> shares)
        => sample.Asked([imaging_measurement_role.ranks], [pixels], (pins, asked) => Ranked(pins, asked, shares, imaging_ranks_order.first));

    private static unsafe imaging_measurement Ranked(PinnedMemory pins, imaging_measurement asked, Seq<float> shares, imaging_ranks_order order)
        => asked with { ranks = pins.Of<imaging_ranks>(new imaging_ranks { shares = pins.Of<float>(shares.ToArray()), count = (nuint)shares.Count, order = order }) };

    private static Fin<PlannedOperation> Described(Sample sample, Measurement.Statistics statistics) {
        (float darkest, float lightest) = ((float)statistics.Darkest, 1f - (float)statistics.Lightest);
        bool trimmed = (darkest, lightest) != (0f, 1f);
        return Fault.Unless(darkest <= lightest, ImagingReason.Range, (statistics.Darkest, statistics.Lightest)).Map(_ => sample.Asked([Answering(statistics.Steady)], [
            sample.Colors with {
                measures = new imaging_measures { x = statistics.X, y = statistics.Y, z = statistics.Z, w = statistics.W },
                stops = statistics.Stops.Flag,
                center = Region(Rectangle.Inflate(sample.Region, -sample.Region.Width / 4, -sample.Region.Height / 4)),
                surround = (float)statistics.Centered,
                band = trimmed ? imaging_measured_band.ranks : imaging_measured_band.none,
                low_rank = 0,
                high_rank = 1,
                gain = statistics.Gain,
                ranged_power = statistics.LightPower,
                chroma_power = statistics.ChromaPower,
                offset = statistics.Offset,
            },
        ], (pins, asked) => Held(pins, trimmed ? Ranked(pins, asked, [darkest, lightest], imaging_ranks_order.ranged) : asked, statistics.Steady))
            .Following(statistics.Steady.IsSome, statistics with { Steady = None, Within = None }));
    }

    private static Fin<PlannedOperation> Summarized(Sample sample, imaging_measured pixels, Measurement.Luminance luminance)
        => luminance.Statistic.Quantile.Match(
            Some: Fin<PlannedOperation> (rank) => rank switch {
                0f => Alone(sample, pixels, imaging_measured_column.least, luminance.Steady),
                1f => Alone(sample, pixels, imaging_measured_column.greatest, luminance.Steady),
                _ => Fault.Unless(luminance.Steady.IsNone, ImagingReason.Unsupported, luminance).Map(_ => Ranked(sample, pixels, [rank])),
            },
            None: () => Alone(sample, pixels, imaging_measured_column.mean, luminance.Steady))
            .Map(operation => operation.Following(luminance.Steady.IsSome, luminance with { Steady = None, Within = None }));

    private static PlannedOperation Alone(Sample sample, imaging_measured pixels, imaging_measured_column column, Option<SteadyReading> steady = default)
        => sample.Asked([Answering(steady)], [pixels with { column = column }], (pins, asked) => Held(pins, asked, steady) with { single = true.Flag });

    // --- [CLIPS]

    private static imaging_measurement_role Answering(Option<SteadyReading> steady) => steady.IsSome ? imaging_measurement_role.followed : imaging_measurement_role.readings;

    private static unsafe imaging_measurement Held(PinnedMemory pins, imaging_measurement asked, Option<SteadyReading> steady)
        => asked with {
            followed = pins.Of(steady.Map(static held => new imaging_followed {
                elapsed = (float)held.Interval.TotalSeconds, rise = (float)held.Rise.TotalSeconds, fall = (float)held.Fall.TotalSeconds, least = held.Within.Low, most = held.Within.High,
            }).ToNullable()),
        };

    // --- [DIFFERENCE]

    private static IO<Unit> Differing(CommandScope scope, Measurement.Difference difference, Sample sample, (MPSImage Image, PixelExtent Size) source, MPSImage destination) {
        PixelExtent analysis = difference.Analysis.Map(source.Size.Fitted).IfNone(source.Size);
        int width = int.Max(1, int.CreateSaturating(double.Round(difference.Window.Pixels(analysis), MidpointRounding.ToEven)));
        imaging_measured error = sample.Read(imaging_reading.difference);
        return from area in IO.lift(Window(difference.Interior, analysis))
               from bounded in IO.lift(Fault.Unless(width <= TexturePool.MaximumExtent, MetalReason.Oversize, width))
               let taps = width is 1 ? ImmutableArray<float>.Empty : [.. Enumerable.Repeat(1f / width, width)]
               let box = taps.IsEmpty ? Seq<ImageFilter.Correlation>() : Seq<ImageFilter.Correlation>(new(width, 1, taps, WrapMode.Clamp), new(1, width, taps, WrapMode.Clamp))
               from rows in IO.lift(PixelExtent.Validated(InternalMetalTypes.imaging_measured_columns, 2))
               from values in scope.Scratch(source.Size)
               from table in scope.Scratch(rows)
               from quantile in scope.Scratch(PixelExtent.Single)
               from measured in scope.Record(sample.Asked([imaging_measurement_role.quantities, imaging_measurement_role.readings, imaging_measurement_role.ranks],
                   [error, error with { reading = imaging_reading.errors }],
                   (pins, asked) => Ranked(pins, asked, [(float)difference.Quantile], imaging_ranks_order.first), difference.Reference), source.Size, values, table, quantile)
               from scaled in PictureOperations.Resized(scope, values, analysis)
               from boxed in box.FoldM(scaled, (held, kernel) =>
                   from answer in scope.Scratch(analysis)
                   from weighed in scope.Record(PictureOperations.Correlated(held, [kernel], imaging_correlation_joining.sum), analysis, answer)
                   select (MPSImage)answer)
               from hotspot in scope.Scratch(PixelExtent.Single)
               from found in scope.Record(Alone(new Sample(boxed, shading_color_alpha.premultiplied, sample.Working), Colors(area), imaging_measured_column.peak), analysis, hotspot)
               from placed in scope.Copy(destination, [
                   (hotspot, new Rectangle(0, 0, 1, 1), Point.Empty), (quantile, new Rectangle(0, 0, 1, 1), new Point(1, 0)),
                   (table, new Rectangle((int)imaging_measured_column.mean, 0, 1, 1), new Point(2, 0)), (table, new Rectangle((int)imaging_measured_column.greatest, 1, 1, 1), new Point(3, 0)),
               ])
               select placed;
    }

    // --- [SCOPES]

    private static Fin<PixelExtent> Plot(VideoScope kind, PixelExtent source)
        => kind is VideoScope.Waveform ? PixelExtent.Validated(int.Min(kind.Plot.Width, source.Width), kind.Plot.Height) : kind.Plot;

    private static imaging_scope Placed(VideoScope kind, PixelExtent plot, Sample sample) {
        imaging_scope scope = new() {
            columns = (uint)plot.Width, rows = (uint)plot.Height, planes = (uint)kind.Planes,
            pixels = Colors(sample.Region, kind is VideoScope.Waveform ? Some(sample.Working) : None, sample.Alpha),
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

    private static unsafe PlannedOperation Counted(Sample sample, imaging_scope scope, params Seq<imaging_measurement_role> written)
        => sample.Asked(written, [scope.pixels], (pins, asked) => asked with {
            scopes = pins.Of<imaging_scope_view>(new imaging_scope_view { drawing = new imaging_scope_drawing { scope = scope } }),
            scope_count = 1,
        });

    private static IO<Unit> Binned(CommandScope scope, Measurement.Histogram asked, Sample sample, (MPSImage Image, PixelExtent Size) source, MPSImage destination)
        => from counts in scope.Stream.Histogram(destination, asked.Scale)
           from counted in scope.Record(Counted(sample, new() {
               kind = imaging_scope_kind.histogram, columns = (uint)asked.Scale.Bins, rows = 1, planes = HistogramScale.Planes, pixels = sample.Colors,
               levels = new() { stops = true.Flag, start = asked.Scale.LowerBound(asked.Scale.Below), bins = asked.Scale.BinsPerStop, toe = asked.Scale.Below / asked.Scale.BinsPerStop },
           }, imaging_measurement_role.tallies, imaging_measurement_role.counts), source.Size, new PlannedSource(counts), destination)
           select unit;

    // --- [LIGHTING]

    private static Seq<(imaging_light_role Role, Rectangle Area)> Tables(Measurement.Lighting lighting)
        => Seq(
                (Role: imaging_light_role.readings, Area: new Rectangle(0, 0, InternalMetalTypes.imaging_measured_columns, (int)imaging_light_row.count)),
                (Role: imaging_light_role.facings, Area: new Rectangle(0, (int)imaging_light_row.count, NativeMethods.imaging_light_facing_side, NativeMethods.imaging_light_facing_side)))
            .Take(lighting.Shaped ? 2 : 1);

    private static imaging_lighting Parameters(Measurement.Lighting lighting, Gamut working)
        => new() {
            light = working.Weights, to_xyz = working.ToXyz.Packed(), view = lighting.Camera.Map(static camera => camera.Metric()).IfNone(default(shading_camera_view)),
            likeness = lighting.Likeness, height = (float)lighting.Height.Radians,
            elapsed = lighting.Clip.Map(static clip => (float)clip.Interval.TotalSeconds).IfNone(0f), settling = lighting.Clip.Map(static clip => (float)clip.Settling.TotalSeconds).IfNone(0f),
        };

    private static IO<Unit> Light(CommandScope scope, Measurement.Lighting lighting, Sample sample, (MPSImage Image, PixelExtent Size) source, MPSImage destination)
        => from seen in IO.lift(Fault.Unless(lighting.Depth.IsNone || lighting.Camera.IsSome, ImagingReason.Missing, nameof(lighting.Camera)))
           from subject in sample.Within.Traverse(within => scope.Image(within).Bind(held => PictureOperations.Resized(scope, held, source.Size))).As()
           from tables in Tables(lighting).MapM(table =>
               IO.lift(PixelExtent.Validated(table.Area.Width, table.Area.Height)).Bind(area => scope.Scratch(area)).Map(image => (table.Role, table.Area, Image: (MPSImage)image)))
           from read in scope.Record(PlannedOperation.Of(nameof(NativeMethods.imaging_lighting_plan), _ => Parameters(lighting, sample.Working) with { region = Region(sample.Region) },
               tables.Map(static table => table.Role), [
                   (imaging_light_role.normals, lighting.Normals), (imaging_light_role.depth, lighting.Depth), (imaging_light_role.scene, source.Image),
                   (imaging_light_role.present, lighting.Present), (imaging_light_role.subject, subject.Map(static held => held.Texture)),
               ]).Following(lighting.Clip.IsSome), source.Size, tables.Map(static table => new PlannedSource(table.Image)))
           from placed in scope.Copy(destination, tables.Map(static table => (table.Image, new Rectangle(Point.Empty, table.Area.Size), table.Area.Location)))
           select placed;

    // --- [NOISE]

    private static int Sizes(Measurement.Noise noise, Size part) => int.Min(noise.Levels, 1 + BitOperations.Log2((uint)int.Max(part.Width, part.Height)));

    private static IO<Unit> Profiled(CommandScope scope, Measurement.Noise noise, Sample sample, (MPSImage Image, PixelExtent Size) source, MPSImage destination)
        => from alike in IO.lift(Fault.Unless(sample.Within.IsNone, ImagingReason.Unsupported, (typeof(Measurement.Noise), nameof(noise.Within))))
           from extent in IO.lift(PixelExtent.Validated(sample.Region.Width, sample.Region.Height))
           from part in extent == source.Size ? IO.pure(source.Image)
               : from cut in scope.Scratch(extent, format: source.Image.FeatureChannelFormat)
                 from copied in scope.Copy(cut, [(source.Image, sample.Region, Point.Empty)])
                 select (MPSImage)cut
           from measured in scope.Record(Restoration.Profiled(new NoiseReduction(1f, 1f, Sizes(noise, sample.Region.Size)) {
               SmoothShare = (float)noise.Smooth, Clipping = noise.ClippingLevel,
           }, part), extent, destination)
           select unit;

    private static Fin<NoiseProfile> Profiled(ReadOnlySpan<Vector4> row, Measurement.Noise noise) {
        Seq<NoisePower> sizes = toSeq(row[1..].ToArray()).Map(static power => new NoisePower(power.X, power.Y)).Strict();
        NoiseProfile found = new(row[0].X, row[0].Y) { Sizes = sizes };
        return Fault.Unless(found.Shot > 0f, ImagingReason.NoSamples, noise).Map(_ => found);
    }

    // --- [CHARTS]

    private static unsafe Fin<PlannedOperation> Patched(Sample sample, ChartPlacement placement) {
        FrameQuad quad = placement.Quad;
        ColorChart chart = placement.Chart;
        Vector2 sides = new(
            (Vector2.Distance(quad.TopLeft, quad.TopRight) + Vector2.Distance(quad.BottomLeft, quad.BottomRight)) / 2f,
            (Vector2.Distance(quad.TopLeft, quad.BottomLeft) + Vector2.Distance(quad.TopRight, quad.BottomRight)) / 2f);
        Vector2 taps = Vector2.Max(Vector2.One, Vector2.Round(placement.Footprint * sides / new Vector2(chart.Columns, chart.Rows), MidpointRounding.ToEven));
        return from finite in Fault.Unless(sides.X is > 0f and < float.PositiveInfinity && sides.Y is > 0f and < float.PositiveInfinity, ImagingReason.Range, sides)
               from sized in Fault.Unless((double)taps.X <= int.MaxValue && (double)taps.Y <= int.MaxValue, MetalReason.Oversize, taps)
               select sample.Asked([imaging_measurement_role.patches], [Colors(sample.Region, alpha: sample.Alpha)], (pins, asked) => asked with {
                   patches = pins.Of<imaging_patches>(new imaging_patches {
                       homography = quad.Homography, columns = (uint)chart.Columns, rows = (uint)chart.Rows, taps_across = (int)taps.X, taps_down = (int)taps.Y, sides = sides,
                   }),
               });
    }

    private static IO<Unit> Viewed(CommandScope scope, Measurement.Patches patches, Sample sample, (MPSImage Image, PixelExtent Size) source, MPSImage destination)
        => from taken in IO.lift(patches.Placement.Panorama.ToFin(Fault.Of(ImagingReason.Missing, nameof(patches.Placement.Panorama))))
           let panorama = new LensProjection.Equirectangular(source.Size)
           from view in scope.Scratch(taken.Lens.Extent)
           from warped in WarpMaps.Drawn(scope, source.Image, view, new Warp(new WarpMap.Lens(taken.Lens, panorama, taken.View.Rotation)) {
               Sampler = new(Sampling.Nearest, panorama.Wrap.Across, panorama.Wrap.Down),
           })
           from operation in IO.lift(Patched(new Sample(view, sample.Alpha, sample.Working), patches.Placement))
           from read in scope.Record(operation, taken.Lens.Extent, destination)
           select unit;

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
            Measurement.Tones tones => Answered(tones, new ReadOnlyMemory2D<Option<LevelRange>>(
                [.. MemoryMarshal.ToEnumerable(Contiguous(texels)).Select(static cell => cell.W > 0f ? Some(new LevelRange(cell.X, cell.Y)) : None)], texels.Height, texels.Width)),
            Measurement.Clipping clipping => Answered(clipping, new ClippedPixels(
                Cell(texels, 0, imaging_measured_column.mean), Cell(texels, 1, imaging_measured_column.mean), Cell(texels, 2, imaging_measured_column.mean)) {
                Count = (int)Cell(texels, 0, imaging_measured_column.amount).Y,
            }),
            Measurement.Difference difference => Answered(difference, Counted(texels.Span[0, 0], difference.Reference).Map(hotspot => Differing(hotspot, texels.Span.GetRowSpan(0)))),
            Measurement.Histogram histogram => Fault.Of(ImagingReason.Unsupported, histogram.Scale),
            Measurement.Scope scope => Answered(scope, Planes(texels, scope.Kind.Planes)),
            Measurement.ScopeCells cells => Answered(cells, PixelExtent.Validated(texels.Width, texels.Height).Bind(source => Plot(cells.Kind, source)).Map(plot => new ScopeCells(plot, texels))),
            Measurement.Palette palette => Answered(palette, Palette.Of(toSeq(Range(0, texels.Width)).Map(at => (Light: texels.Span[0, at], Place: texels.Span[1, at].AsVector2())).Map(found =>
                new PaletteColor(new Unicolour(measured.Working.Configuration, ColourSpace.RgbLinear, found.Light.X, found.Light.Y, found.Light.Z), found.Light.W) {
                    Place = Some(found.Place),
                })).Map(found => found.Joined(palette.JoinTolerance))),
            Measurement.Lighting lighting => Answered(lighting, Answer(Lit(texels, lighting, measured.Working), measured.Working)),
            Measurement.Noise noise => Answered(noise, Profiled(texels.Span.GetRowSpan(0), noise)),
            Measurement.Patches patches => Answered(patches, toSeq(MemoryMarshal.ToEnumerable(Contiguous(texels)))
                .Map((texel, patch) => Fault.Unless(texel.W > 0f, ImagingReason.NoSamples, patches.Placement.Chart.D50.Count, patch).Map(_ => texel.AsVector3()))
                .Traverse(identity).As()
                .Bind(colors => ChartSamples.Validated(patches.Placement.Chart, measured.Working, colors))),
        };

        static Fin<object> Answered<T>(IMeasurement<T> _, Fin<T> value) where T : notnull => value.Map(static object (held) => held);
    }

    private static Fin<PixelStatistics> Described(ReadOnlySpan<Vector4> row, Measurement.Statistics statistics) {
        (Vector4 amount, Vector4 place) = (row[(int)imaging_measured_column.amount], row[(int)imaging_measured_column.place]);
        Vector4 middle = new(statistics.Stops ? float.Log2(Metering.MiddleGray) : 0f);
        PixelStatistics found = new(
            row[(int)imaging_measured_column.mean] - middle, row[(int)imaging_measured_column.deviation], row[(int)imaging_measured_column.least] - middle, row[(int)imaging_measured_column.greatest] - middle) {
            Count = (int)amount.Y,
            Share = Fraction.Clamped(amount.Z),
            Place = UnitPoint.Clamped(place.AsVector2()),
            Spread = new Vector2(place.Z, place.W),
            Peak = UnitPoint.Clamped(row[(int)imaging_measured_column.peak].AsVector2()),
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

    private static Vector4 Cell(ReadOnlyMemory2D<Vector4> texels, int row, imaging_measured_column column) => texels.Span[row, (int)column];

    private static ReadOnlyMemory<Vector4> Contiguous(ReadOnlyMemory2D<Vector4> texels) {
        return texels.TryGetMemory(out ReadOnlyMemory<Vector4> flat) ? flat : Packed(texels);

        static ReadOnlyMemory<Vector4> Packed(ReadOnlyMemory2D<Vector4> rows) {
            Vector4[] packed = GC.AllocateUninitializedArray<Vector4>(checked((int)rows.Length));
            rows.Span.CopyTo(packed.AsSpan());
            return packed;
        }
    }

    private static Seq<ReadOnlyMemory2D<float>> Planes(ReadOnlyMemory2D<Vector4> texels, int planes) {
        ReadOnlyMemory<Vector4> flat = Contiguous(texels);
        float[] samples = GC.AllocateUninitializedArray<float>(checked(planes * flat.Length));
        return toSeq(Range(0, planes)).Map(plane => {
            MemoryMarshal.Cast<Vector4, float>(flat.Span).AsSpan2D(flat.Length, 4).GetColumn(plane).CopyTo(samples.AsSpan(plane * flat.Length, flat.Length));
            return new ReadOnlyMemory2D<float>(samples, plane * flat.Length, texels.Height, texels.Width, 0);
        }).Strict();
    }

    private static unsafe imaging_light Lit(ReadOnlyMemory2D<Vector4> texels, Measurement.Lighting lighting, Gamut working) {
        using PinnedMemory pins = new();
        Seq<nint> tables = Tables(lighting).Map(table =>
            (nint)pins.Of(Contiguous(texels.Slice(table.Area.Y, table.Area.X, table.Area.Height, table.Area.Width)))).Strict();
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
                Temperature = light.temperature > 0f ? Some(new Wacton.Unicolour.Temperature(light.temperature, light.tint)) : None, ColorGap = light.color_gap,
                Ratio = light.ratio, Range = light.range, Exposure = light.exposure, Mean = light.mean, Split = light.split, Backlight = light.backlight, Steepest = light.steepest,
                Style = light.style switch {
                    imaging_light_style.low_key => LightingStyle.LowKey,
                    imaging_light_style.middle_key => LightingStyle.MiddleKey,
                    imaging_light_style.high_key => LightingStyle.HighKey,
                },
            };
}
