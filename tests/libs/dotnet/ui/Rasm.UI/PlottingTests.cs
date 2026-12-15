using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using CsCheck;
using MathNet.Numerics.LinearAlgebra;
using NodaTime;
using Rasm.Testing;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit.Sdk;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlottingTests {
    private static HostAppearance Appearance { get; } = new(new Palette(Css.White, Css.Black, Css.RoyalBlue), TextFace.Empty, 13f, 24f, 0.25f, new QuantityFormat(CultureInfo.InvariantCulture));

    // --- [SAMPLES_AND_SUMMARY]

    [Fact]
    public void SamplesPyramidMatchesBruteForceExtremaAndSplitsNaNRuns() {
        float[] raw = [.. Enumerable.Range(0, 512).Select(static i => i switch {
            73 => 42.5f,
            319 => -37.25f,
            _ => MathF.Sin(i * 0.17f) * 10f,
        })];

        Samples samples = new(raw);
        AxisRange domain = AxisRange.Validated(0f, 511f).ThrowIfFail();
        PlotPlane.Cartesian plane = new(new Axis.Linear(domain), new Axis.Linear(AxisRange.Validated(-50f, 50f).ThrowIfFail()));

        Seq<Vector2[]> decimated = samples.Decimated(plane, domain, 16f, [(0, raw.Length)]);
        Seq<float> yFractions = decimated.Bind(static line => toSeq(line)).Map(static p => p.Y).Strict();
        float expectedMinFrac = plane.Fraction(PhysicalAxis.Vertical, -37.25f);
        float expectedMaxFrac = plane.Fraction(PhysicalAxis.Vertical, 42.5f);

        Assert.Equal(expectedMinFrac, yFractions.Min(float.PositiveInfinity), precision: 3);
        Assert.Equal(expectedMaxFrac, yFractions.Max(float.NegativeInfinity), precision: 3);

        Samples withGaps = new(new[] { 1f, 2f, float.NaN, 4f, 5f, float.PositiveInfinity, 7f });
        Seq<(int Start, int End)> runs = withGaps.Runs((0, 7));
        Assert.Equal([(0, 2), (3, 5), (6, 7)], runs);

        float[] fiveValues = [1f, 2f, 3f, 4f, 5f];
        Summary summary = Summary.Of(new Samples(fiveValues)).ThrowIfFail();
        Assert.Equal(1f, summary.Minimum);
        Assert.Equal(3f, summary.Median);
        Assert.Equal(5f, summary.Maximum);
        Expect.FailedReason(Summary.Validated(5f, 4f, 3f, 2f, 1f), UIReason.Order);
    }

    // --- [AXES]

    [Fact]
    public void AllAxisSubtypesInvertFractionAndValueRoundTrip() {
        AxisRange linearRange = AxisRange.Validated(-20f, 80f).ThrowIfFail();
        AxisRange invertedRange = AxisRange.Validated(100f, 0f).ThrowIfFail();
        AxisRange logRange = AxisRange.Validated(1f, 1000f).ThrowIfFail();
        AxisRange timeRange = AxisRange.Validated(0f, 86400f * 3f).ThrowIfFail();
        AxisRange periodicRange = AxisRange.Validated(0f, 360f).ThrowIfFail();

        DateTimeZone ny = DateTimeZoneProviders.Tzdb["America/New_York"];
        Instant dstSpring = Instant.FromUtc(2026, 3, 7, 0, 0);

        Seq<Axis> axes = [
            new Axis.Linear(linearRange),
            new Axis.Linear(invertedRange),
            new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()) { Exponent = Factor.Validated(0.5f).ThrowIfFail() },
            new Axis.SymLog(AxisRange.Validated(-100f, 100f).ThrowIfFail()) { Constant = Factor.Validated(2f).ThrowIfFail() },
            Axis.Log.Validated(logRange, 10f).ThrowIfFail(),
            Axis.Time.Validated(timeRange, dstSpring, ny).ThrowIfFail(),
            Axis.Band.Validated(["A", "B", "C", "D"], Fraction.Validated(0.2f).ThrowIfFail()).ThrowIfFail(),
            new Axis.Warped(AxisRange.Validated(0f, 10f).ThrowIfFail(), static x => x * x, MathF.Sqrt),
            new Axis.Periodic(periodicRange, Grid: 12, Snap: 24),
        ];

        Gen.Int[0, axes.Count - 1].Select(Gen.Float[0.05f, 0.95f]).Sample((index, frac) => {
            Axis axis = axes[index];
            float value = axis.Value(frac);
            float back = axis.Fraction(value);
            Assert.Equal(frac, back, tolerance: 1e-3f);
        });

        Axis.Periodic periodic = new(periodicRange, Grid: 12, Snap: 24);
        Assert.Equal(-20f, periodic.Delta(10f, 350f), precision: 3);
        Assert.Equal(2, periodic.Spans(350f, 20f).Length);

        Axis.Time timeAxis = Axis.Time.Validated(timeRange, dstSpring, ny).ThrowIfFail();
        Assert.NotEmpty(timeAxis.Ticks(0.1f));
        Assert.False(string.IsNullOrEmpty(timeAxis.Formatted(3600f, Appearance.Format)));
    }

    [Fact]
    public void LinearAxisTicksHandlesLargeOffsetDomainWithoutOverflow() {
        AxisRange largeOffset = AxisRange.Validated(1e10f, 1e10f + 10_000f).ThrowIfFail();
        Axis.Linear axis = new(largeOffset);

        Seq<Tick> ticks = axis.Ticks(0.001f);
        Assert.NotEmpty(ticks);
        Assert.Contains(ticks, static tick => tick.Major);
        Assert.All(ticks, tick => Assert.InRange(tick.Value, largeOffset.Low, largeOffset.High));

        Seq<Tick> tinyStep = new Axis.Linear(AxisRange.Unit).Ticks(1e-11f);
        Assert.Empty(tinyStep);
    }

    [Theory]
    [InlineData(0f, "0")]
    [InlineData(-1f, "-1")]
    [InlineData(float.NaN, "NaN")]
    public void LogAxisFormattedHandlesNonPositiveValuesWithoutOverflow(float badValue, string expected) {
        Axis.Log log = Axis.Log.Validated(AxisRange.Validated(1f, 1000f).ThrowIfFail(), 10f).ThrowIfFail();
        Assert.Equal(expected, log.Formatted(badValue, Appearance.Format), StringComparer.Ordinal);
    }

    // --- [FUNCTION_GRAPHS]

    [Theory]
    [InlineData(-100_000f, 100_000f, 0f, 1f)]
    [InlineData(100_000f, -100_000f, 1f, 0f)]
    public void GraphSamplesOnlyVisibleDeviceColumns(float from, float to, float start, float end) {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(1_000f, 100f));
        List<float> evaluated = [];
        Figure.Graph graph = new(AxisRange.Validated(from, to).ThrowIfFail(), x => {
            evaluated.Add(x);
            return x;
        });
        Pen pen = Pen.Hit with { Device = SKMatrix.CreateScale(2f, 8f) };
        using SKPathBuilder builder = new();
        graph.Edges(builder, frame, pen);
        using SKPath path = builder.Detach();

        Assert.Equal(2_001, evaluated.Count);
        Assert.Equal(start, evaluated[0]);
        Assert.Equal(end, evaluated[^1]);
        Assert.All(evaluated, static x => Assert.InRange(x, 0f, 1f));
        Assert.Equal(frame.Point(new Vector2(start)), path.GetPoint(0));
        Assert.Equal(frame.Point(new Vector2(end)), path.LastPoint);
    }

    [Fact]
    public void GraphInvertsReversedLogColumnsAndPreservesGaps() {
        Axis.Log horizontal = Axis.Log.Validated(AxisRange.Validated(256f, 1f).ThrowIfFail(), 2f).ThrowIfFail();
        PlotPlane.Cartesian plane = new(horizontal, new Axis.Linear(AxisRange.Validated(0f, 8f).ThrowIfFail()));
        PlotFrame frame = plane.In(SKRect.Create(128f, 64f));
        List<float> evaluated = [];
        Figure.Graph graph = new(AxisRange.Validated(0f, 16f).ThrowIfFail(), x => {
            evaluated.Add(x);
            return x is > 2f and < 8f ? float.NaN : MathF.Log2(x);
        });
        using SKPathBuilder builder = new();
        graph.Edges(builder, frame, Pen.Hit);
        using SKPath path = builder.Detach();

        Assert.Equal(1f, evaluated[0]);
        Assert.Equal(16f, evaluated[^1]);
        Assert.All(evaluated.Zip(evaluated.Skip(1)), pair =>
            Assert.InRange((horizontal.Fraction(pair.First) - horizontal.Fraction(pair.Second)) * frame.Pixels(PhysicalAxis.Horizontal), 0.98f, 1.001f));
        Assert.Equal(frame.Point(new Vector2(1f, 0f)), path.GetPoint(0));
        Assert.Equal(frame.Point(new Vector2(16f, 4f)), path.LastPoint);
        Assert.True(graph.Hits(frame, frame.Point(new Vector2(1.5f, MathF.Log2(1.5f))), 0.1f));
        Assert.False(graph.Hits(frame, frame.Point(new Vector2(4f, 2f)), 0.1f));
        Assert.True(graph.Hits(frame, frame.Point(new Vector2(12f, MathF.Log2(12f))), 0.1f));
        Assert.True(graph.Nearest(frame, frame.Point(new Vector2(32f, 5f)), None).IsNone);
    }

    [Fact]
    public void GraphOutsideTheVisibleDomainSkipsEvaluation() {
        Axis.Warped horizontal = new(AxisRange.Unit,
            static x => x is >= 0f and <= 1f ? x : throw FailException.ForFailure("the axis transform is defined on its display domain"),
            static x => x);
        PlotFrame frame = new PlotPlane.Cartesian(horizontal, new Axis.Linear(AxisRange.Unit)).In(SKRect.Create(256f, 128f));
        Figure.Graph graph = new(AxisRange.Validated(2f, 4f).ThrowIfFail(), static _ => throw FailException.ForFailure("the graph domain lies outside the view"));
        using SKPathBuilder builder = new();
        graph.Edges(builder, frame, Pen.Hit);
        using SKPath path = builder.Detach();

        Assert.True(path.IsEmpty);
        Assert.False(graph.Hits(frame, new SKPoint(128f, 64f), 1f));
        Assert.True(graph.Nearest(frame, new SKPoint(128f, 64f), None).IsNone);
    }

    // --- [PLANES_AND_GUIDES]

    [Fact]
    public void PolarAndMappedPlanesRoundTripPointAndAtAndGuidesComputeGutters() {
        PlotPlane.Polar polar = new(
            new Axis.Periodic(AxisRange.Validated(0f, 360f).ThrowIfFail(), Grid: 12, Snap: 24),
            new Axis.Linear(AxisRange.Validated(0f, 10f).ThrowIfFail()));
        PlotFrame polarFrame = polar.In(SKRect.Create(0f, 0f, 200f, 200f));
        Vector2 sample = new(90f, 6f);
        SKPoint pixel = polarFrame.Point(sample);
        Vector2 recovered = polarFrame.At(pixel).IfNone(static () => throw FailException.ForFailure("expected polar inverse"));
        Assert.Equal(sample.X, recovered.X, precision: 2);
        Assert.Equal(sample.Y, recovered.Y, precision: 2);

        PlotPlane.Mapped mapped = PlotPlane.Mapped.Validated(
            new Axis.Linear(AxisRange.Validated(-10f, 10f).ThrowIfFail()),
            new Axis.Linear(AxisRange.Validated(-5f, 5f).ThrowIfFail()),
            static p => new Vector2(p.X * 2f, p.Y * 3f),
            static p => new Vector2(p.X / 2f, p.Y / 3f),
            static (x, y) => SKRect.Create(x.Low * 2f, y.Low * 3f, MathF.Abs(x.Span) * 2f, MathF.Abs(y.Span) * 3f)).ThrowIfFail();
        PlotFrame mappedFrame = mapped.In(SKRect.Create(0f, 0f, 200f, 100f));
        Vector2 mRecovered = mappedFrame.At(mappedFrame.Point(new Vector2(4f, -2f))).IfNone(static () => throw FailException.ForFailure("expected mapped inverse"));
        Assert.Equal(4f, mRecovered.X, precision: 2);
        Assert.Equal(-2f, mRecovered.Y, precision: 2);

        using Shaping shaping = new();
        SolvedTheme solved = Theme.Of(Appearance).Solved(Appearance).ThrowIfFail();
        View.Plotted plot = new(PlotPlane.Cartesian.Unit) {
            Guides = [new Guide(PhysicalAxis.Horizontal) { Title = "X" }, new Guide(PhysicalAxis.Vertical) { Title = "Y" }],
        };
        LayoutNode laid = Layouts.Arrange(new LayoutPass([], [], shaping, Appearance.Format, Tier.Panel, 300f), Cascade.Root(solved, solved.Over(Tier.Panel, None), Tier.Panel),
            new Key.Named("pane"), plot, new SKSize(300f, 200f));
        Assert.True(laid.Data.Width < laid.Frame.Width);
        Assert.True(laid.Data.Height < laid.Frame.Height);
    }

    // --- [ARRANGEMENTS]

    [Fact]
    public void TreemapConservesAreaWithoutOverlapAndTreeLinksEveryNode() {
        Hierarchy root = Hierarchy.Group(new Key.Named("root"), [
            Hierarchy.Leaf(new Key.Named("a"), 50f).ThrowIfFail(),
            Hierarchy.Leaf(new Key.Named("b"), 30f).ThrowIfFail(),
            Hierarchy.Leaf(new Key.Named("c"), 20f).ThrowIfFail(),
        ]);
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(0f, 0f, 200f, 100f));
        Seq<Arranged> rects = Hierarchies.Treemap(frame, root).ThrowIfFail();
        Seq<Figure.Region> leaves = rects.Tail.Choose(static a => a.Figure switch {
            Figure.Region region => Some(region),
            Figure.Path or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Points or Figure.Bars or Figure.Box or Figure.Field or Figure.Label => None,
        }).Strict();
        Assert.Equal(3, leaves.Count);

        float totalArea = leaves.Sum(static r => MathF.Abs(r.First.IfNone(AxisRange.Unit).Span * r.Second.IfNone(AxisRange.Unit).Span));
        Assert.Equal(1f, totalArea, precision: 3);

        Assert.All(
            from i in Enumerable.Range(0, leaves.Count)
            from j in Enumerable.Range(i + 1, leaves.Count - i - 1)
            select (First: leaves[i], Second: leaves[j]),
            static pair => {
                AxisRange x1 = pair.First.First.IfNone(AxisRange.Unit);
                AxisRange y1 = pair.First.Second.IfNone(AxisRange.Unit);
                AxisRange x2 = pair.Second.First.IfNone(AxisRange.Unit);
                AxisRange y2 = pair.Second.Second.IfNone(AxisRange.Unit);
                bool overlaps = float.Min(x1.High, x2.High) - float.Max(x1.Low, x2.Low) > 1e-4f
                    && float.Min(y1.High, y2.High) - float.Max(y1.Low, y2.Low) > 1e-4f;
                Assert.False(overlaps);
            });

        Network tree = Hierarchies.Tree(frame, root);
        Assert.Equal(4, tree.Nodes.Count);
        Assert.Equal(3, tree.Links.Count);
    }

    [Fact]
    public void SankeyRejectsCyclesAndDuplicatesAndChordValidatesMatrix() {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(0f, 0f, 200f, 100f));
        Key a = new Key.Named("a");
        Key b = new Key.Named("b");
        Key c = new Key.Named("c");

        Seq<Flow> cyclic = [
            Flow.Validated(new Key.Named("f1"), a, b, 10f).ThrowIfFail(),
            Flow.Validated(new Key.Named("f2"), b, a, 5f).ThrowIfFail(),
        ];
        Expect.FailedReason(Flows.Sankey(frame, cyclic, Fraction.Validated(0.1f).ThrowIfFail(), Fraction.Validated(0.1f).ThrowIfFail()), UIReason.Order);

        Seq<Flow> duplicate = [
            Flow.Validated(new Key.Named("dup"), a, b, 10f).ThrowIfFail(),
            Flow.Validated(new Key.Named("dup"), b, c, 5f).ThrowIfFail(),
        ];
        Expect.FailedReason(Flows.Sankey(frame, duplicate, Fraction.Validated(0.1f).ThrowIfFail(), Fraction.Validated(0.1f).ThrowIfFail()), UIReason.Repeated);

        Seq<Flow> dag = [
            Flow.Validated(new Key.Named("e1"), a, b, 10f).ThrowIfFail(),
            Flow.Validated(new Key.Named("e2"), b, c, 10f).ThrowIfFail(),
        ];
        Network sankey = Flows.Sankey(frame, dag, Fraction.Validated(0.1f).ThrowIfFail(), Fraction.Validated(0.1f).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(3, sankey.Nodes.Count);
        Assert.Equal(2, sankey.Links.Count);

        PlotPlane.Polar polar = new(new Axis.Periodic(AxisRange.Validated(0f, 360f).ThrowIfFail(), 12, 24), new Axis.Linear(AxisRange.Unit));
        Matrix<float> matrix = Matrix<float>.Build.DenseOfRowArrays([0f, 10f, 5f], [4f, 0f, 8f], [2f, 6f, 0f]);
        Network chord = Flows.Chord(polar, [a, b, c], matrix, Fraction.Validated(0.05f).ThrowIfFail(), Fraction.Validated(0.8f).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(3, chord.Nodes.Count);
        Assert.Equal(3, chord.Links.Count);

        Expect.FailedReason(Flows.Chord(polar, [a, b, c], matrix, Fraction.Validated(0.4f).ThrowIfFail(), Fraction.Validated(0.8f).ThrowIfFail()), UIReason.Range);
    }

    [Fact]
    public void ContoursEmitDisjointIslandsSeparatelyAndNestTrueHolesOnly() {
        const int Size = 11;
        float[] twoPeaks = [..
            from r in Enumerable.Range(0, Size)
            from c in Enumerable.Range(0, Size)
            let d1 = float.Hypot(c - 2.5f, r - 5f)
            let d2 = float.Hypot(c - 8.5f, r - 5f)
            select float.Max(MathF.Exp(-(d1 * d1) / 2f), MathF.Exp(-(d2 * d2) / 2f))];
        Seq<Arranged> islands = Densities.Contours(PlotPlane.Cartesian.Unit, new Figure.Field(Size, Size, new Samples(twoPeaks)), [0.5f]);
        Assert.Equal(2, islands.Count);
        Assert.Equal(2, toHashSet(islands.Map(static a => a.Key)).Count);
        Assert.True(islands.ForAll(static a => a.Figure is Figure.Path { Holes.IsEmpty: true }));

        Assert.All(Seq((Valley: 0.2f, Islands: 1), (Valley: -0.2f, Islands: 2)), static saddle =>
            Assert.Equal(saddle.Islands, Densities.Contours(PlotPlane.Cartesian.Unit,
                new Figure.Field(2, 2, new Samples(new[] { 1f, saddle.Valley, saddle.Valley, 1f })), [0.5f]).Count));

        float[] volcano = [..
            from r in Enumerable.Range(0, Size)
            from c in Enumerable.Range(0, Size)
            let dist = float.Hypot(c - 5f, r - 5f)
            select dist is >= 1.5f and <= 3.5f ? 1f : 0f];
        Seq<Arranged> donut = Densities.Contours(PlotPlane.Cartesian.Unit, new Figure.Field(Size, Size, new Samples(volcano)), [0.5f]);
        Arranged ring = Assert.Single(donut);
        Figure.Path donutPath = Assert.IsType<Figure.Path>(ring.Figure);
        Assert.Single(donutPath.Holes);
    }

    [Fact]
    public void HexbinsConservePointCountDodgedRespectsSeparationAndMeshesCoverSites() {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(0f, 0f, 200f, 200f));
        Seq<Vector2> points = toSeq(Range(0, 25)).Map(static i => new Vector2(i % 5 * 0.2f + 0.1f, i / 5 * 0.2f + 0.1f)).Strict();

        Seq<Arranged> bins = Densities.Hexbins(frame, points, Factor.Validated(15f).ThrowIfFail());
        Assert.Equal(points.Count, (int)bins.Sum(static b => b.Weight));

        Factor radius = Factor.Validated(6f).ThrowIfFail();
        Figure.Points dodged = Distributions.Dodged(frame, PhysicalAxis.Horizontal, [0.5f, 0.5f, 0.51f, 0.52f, 0.52f, 0.8f], radius);
        Seq<SKPoint> placed = frame.Points(dodged.At);
        Assert.All(
            from i in Enumerable.Range(0, placed.Count)
            from j in Enumerable.Range(i + 1, placed.Count - i - 1)
            select SKPoint.Distance(placed[i], placed[j]),
            distance => Assert.True(distance >= 2f * (float)radius - 0.1f));

        Seq<Vector2> sites = [new(0.1f, 0.1f), new(0.9f, 0.1f), new(0.5f, 0.9f), new(0.5f, 0.4f)];
        Network mesh = Meshes.Triangulated(frame, sites);
        Assert.NotEmpty(mesh.Nodes);
        Assert.True(mesh.Hull.IsSome);

        Seq<Arranged> voronoi = Meshes.Voronoi(frame, sites);
        Assert.Equal(sites.Count, voronoi.Count);
    }

    // --- [CHARTS_AND_STACKING]

    [Fact]
    public void HistogramKeepsOneFullBinAndRequiresIncreasingEdges() {
        Key key = new Key.Named("histogram");
        float[] points = [0.25f, 0.75f, 1.25f];
        Samples data = new(points);

        Series series = Series.Histogram(key, "Histogram", data, Some<Seq<float>>([0f, 1f])).ThrowIfFail();

        Assert.Equal([2f], Assert.IsType<Figure.Bars>(series.Figure).Values.Values.ToArray());
        Assert.True(Series.Histogram(key, "Histogram", data, Some<Seq<float>>([1f, 0f])).IsFail);
        Assert.True(Series.Histogram(key, "Histogram", data, Some<Seq<float>>([0f])).IsFail);
    }

    [Fact]
    public void SeriesStatisticsAndNormalizedStackingMatchAnalyticalOracles() {
        float[] histData = [0.5f, 1.5f, 1.8f, 2.5f];
        Series hist = Series.Histogram(new Key.Named("h"), "Hist", new Samples(histData), Some<Seq<float>>([0f, 1f, 2f, 3f])).ThrowIfFail();
        Figure.Bars histBars = Assert.IsType<Figure.Bars>(hist.Figure);
        Assert.Equal([1f, 2f, 1f], histBars.Values.Values.ToArray());

        float[] kdeData = [0f, 0.2f, -0.2f];
        Series density = Series.Density(new Key.Named("d"), "KDE", new Samples(kdeData), Factor.Validated(0.5f).ThrowIfFail(), AxisRange.Validated(-2f, 2f).ThrowIfFail(), 16).ThrowIfFail();
        Figure.Curve kdeCurve = Assert.IsType<Figure.Curve>(density.Figure);
        Assert.True(kdeCurve.Samples.Values.Span[8] > kdeCurve.Samples.Values.Span[0]);

        Seq<Vector2> quadratic = [new(0f, 1f), new(1f, 4f), new(2f, 9f), new(3f, 16f)];
        Series regression = Series.Regression(new Key.Named("r"), "Fit", quadratic, order: 2).ThrowIfFail();
        Figure.Graph fitGraph = Assert.IsType<Figure.Graph>(regression.Figure);
        Assert.Equal(25f, fitGraph.Function(4f), precision: 2);

        AxisRange domain = AxisRange.Validated(0f, 2f).ThrowIfFail();
        float[] s1Data = [1f, 2f, 3f];
        float[] s2Data = [3f, 2f, 1f];
        Seq<Series> series = [
            new(new Key.Named("s1"), "S1", new Figure.Bars(domain, new Samples(s1Data))),
            new(new Key.Named("s2"), "S2", new Figure.Bars(domain, new Samples(s2Data))),
        ];
        Seq<Series> normalized = Stacking.Normalized.Arranged(series, PlotPlane.Cartesian.Unit).ThrowIfFail();
        Figure.Bars topBars = Assert.IsType<Figure.Bars>(normalized[1].Figure);
        Assert.Equal([1f, 1f, 1f], topBars.Values.Values.ToArray());
    }

    [Fact]
    public void ChartDrawnSupportsDualTitledYAxesWithoutCrashingInDescribed() {
        Chart chart = new(new Series(new Key.Named("s1"), "Series 1", new Figure.Path([new Vector2(0f, 0f), new Vector2(1f, 1f)]))) {
            Plane = PlotPlane.Cartesian.Unit,
            Guides = Some<Seq<Guide>>([
                new Guide(PhysicalAxis.Horizontal) { Title = "Time" },
                new Guide(PhysicalAxis.Vertical) { Edge = Fraction.MinValue, Title = "Temperature" },
                new Guide(PhysicalAxis.Vertical) { Edge = Fraction.MaxValue, Title = "Pressure" },
            ]),
        };

        View drawn = chart.Drawn(new Context(Theme.Of(Appearance).Solved(Appearance).ThrowIfFail(), Phase.Of([]), Tier.Panel, Appearance.Format, 400f));
        ChartDescription description = drawn.Spoken.Chart.IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(Some("Temperature"), description.Axes[1].Title);
    }
}
