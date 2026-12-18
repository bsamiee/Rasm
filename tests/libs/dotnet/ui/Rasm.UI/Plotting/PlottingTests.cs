using System.Numerics;
using CsCheck;
using NodaTime;
using Rasm.Testing;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Rendering;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlottingTests(RasterFixture ui) {

    // --- [AXES]

    public static TheoryData<Seq<(float Value, float Share)>, UIReason> InvalidStops
        => new() {
            { [(0f, 0f)], UIReason.Range },
            { [(0f, 0f), (float.NaN, 1f)], UIReason.Range },
            { [(0f, 0f), (1f, float.BitIncrement(1f))], UIReason.Range },
            { [(0f, 0f), (1f, 0f)], UIReason.Order },
            { [(0f, 0f), (0f, 1f)], UIReason.Order },
            { [(1f, 0f), (0f, 1f)], UIReason.Order },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidStops))]
    public void AlignmentRejectsStopsWithoutAFiniteOrderedInverseBeforeDrawing(Seq<(float Value, float Share)> stops, UIReason reason)
        => Expect.FailedReason(Axis.Aligned.Validated(new Axis.Linear(AxisRange.Unit), stops), reason);

    [Fact]
    public void AnAlignedAxisInterpolatesBothSidesOfAnUnevenStop()
        => Gen.Int[1, 15].Select(Gen.Int[1, 15]).Sample(static (progressStep, segmentStep) => {
            Axis basis = new Axis.Linear(AxisRange.Validated(0f, 12f).ThrowIfFail());
            Axis start = Axis.Aligned.Validated(basis, [(0f, 0f), (4f, 0.25f), (12f, 1f)]).ThrowIfFail();
            Axis end = Axis.Aligned.Validated(basis, [(0f, 0f), (4f, 0.75f), (12f, 1f)]).ThrowIfFail();
            float progress = progressStep / 16f;
            float segment = segmentStep / 16f;
            float stop = 0.25f + progress / 2f;

            Axis moving = Assert.Single(start.Toward(end, progress).ToSeq());

            Assert.Equal(stop * segment, moving.Fraction(4f * segment), tolerance: 1e-5f);
            Assert.Equal(4f + 8f * segment, moving.Value(stop + (1f - stop) * segment), tolerance: 1e-4f);
        });

    [Fact]
    public void EqualDistancesOnAReversedLogAxisRepresentEqualRatios()
        => Gen.Int[-8, 0].Select(Gen.Int[2, 12], Gen.Int[1, 15]).Sample(static (lowestPower, octaves, sixteenths) => {
            float share = sixteenths / 16f;
            AxisRange domain = AxisRange.Validated(float.Exp2(lowestPower + octaves), float.Exp2(lowestPower)).ThrowIfFail();
            Axis axis = Axis.Log.Validated(domain, 2f).ThrowIfFail();
            float expected = float.Exp2(lowestPower + (1f - share) * octaves);

            Assert.Equal(share, axis.Fraction(expected), tolerance: 1e-5f);
            Assert.Equal(1f, axis.Value(share) / expected, tolerance: 1e-5f);
        });

    [Fact]
    public void APlotUsesTheUsualScaleRangeEvenWhenItsDataExceedsThatRange() {
        Scale scale = Scale.Free.Within(-100d, 100d) with { Usual = Some((-4d, 12d)) };

        Axis axis = Axis.Over(scale)(Reach.Of(-70f, 90f)).ThrowIfFail();

        Assert.Equal(0.25f, axis.Fraction(0f), tolerance: 1e-6f);
        Assert.Equal(8f, axis.Value(0.75f), tolerance: 1e-6f);
    }

    [Fact]
    public void DailyTicksStayAtLocalMidnightAcrossSpringForward() {
        const float Day = 86_400f;
        Axis.Time axis = Axis.Time.Validated(AxisRange.Validated(0f, 3f * Day).ThrowIfFail(),
            Instant.FromUtc(2026, 3, 7, 5, 0), DateTimeZoneProviders.Tzdb["America/New_York"]).ThrowIfFail();

        Seq<float> daily = axis.Ticks(0.25f).Filter(static tick => tick.Major).Map(static tick => tick.Value).Strict();

        Assert.Equal([0f, Day, 2f * Day - 3_600f, 3f * Day - 3_600f], daily);
    }

    [Fact]
    public void TicksAtLargeOffsetsHaveDistinctDisplayValues() {
        const float Low = 1e10f;
        Axis.Linear axis = new(AxisRange.Validated(Low, Low + 10_000f).ThrowIfFail());

        (float Value, bool Major)[] ticks = [.. axis.Ticks(0.001f)];

        Assert.Contains(ticks, static tick => tick.Major);
        Assert.All(ticks, tick => Assert.InRange(tick.Value, axis.Domain.Low, axis.Domain.High));
        Assert.Equal(ticks.Length, ticks.Select(static tick => tick.Value).Distinct().Count());
    }

    [Fact]
    public void ASymmetricLogAxisStaysLinearAcrossMagnitudesFarBelowItsConstant()
        => Gen.Int[1, 15].Sample(static sixteenths => {
            const float Depth = 1e-20f;
            float share = sixteenths / 16f;
            Axis axis = new Axis.SymLog(AxisRange.Validated(0f, Depth).ThrowIfFail());

            Assert.Equal(share, axis.Fraction(share * Depth), tolerance: 1e-6f);
            Assert.Equal(1f, axis.Value(share) / (share * Depth), tolerance: 1e-6f);
        });

    [Fact]
    public void FiveMinuteTicksCoverTheRepeatedHourAfterFallBack() {
        Axis.Time axis = Axis.Time.Validated(AxisRange.Validated(0f, 1_800f).ThrowIfFail(),
            Instant.FromUtc(2026, 11, 1, 6, 0), DateTimeZoneProviders.Tzdb["America/New_York"]).ThrowIfFail();

        Seq<float> majors = axis.Ticks(0.1f).Filter(static tick => tick.Major).Map(static tick => tick.Value).Strict();

        Assert.Equal([0f, 300f, 600f, 900f, 1_200f, 1_500f, 1_800f], majors);
    }

    [Fact]
    public void PeriodicTicksSplitAPeriodNearTheSingleLimitIntoFiniteEqualParts() {
        Axis.Periodic axis = new(AxisRange.Validated(0f, float.MaxValue).ThrowIfFail(), 4, 4);

        float[] shares = [.. axis.Ticks(0.25f).Map(static tick => tick.Value / float.MaxValue)];

        Expect.Close([0f, 0.25f, 0.5f, 0.75f], shares, 1e-6f);
    }

    // --- [PROJECTIONS]

    [Fact]
    public void PolarCoordinatesKeepACircularScaleInsideANonSquareFrame() {
        PlotPlane.Polar plane = new(new Axis.Periodic(AxisRange.Validated(0f, 360f).ThrowIfFail(), 12, 24), Some<Axis>(new Axis.Linear(AxisRange.Unit)));
        PlotFrame frame = plane.In(SKRect.Create(20f, 10f, 200f, 100f));

        Expect.Close(new SKPoint(120f, 35f), frame.Point(new Vector2(90f, 0.5f)), 1e-4f, static (want, got) => SKPoint.Distance(want, got));
        Expect.Close(new Vector2(270f, 0.5f), Assert.Single(frame.At(new SKPoint(120f, 85f)).ToSeq()), 1e-4f, static (want, got) => Vector2.Distance(want, got));
    }

    [Fact]
    public void AProjectedWorldOffsetSurvivesDataToScreenConversion() {
        Axis x = new Axis.Linear(AxisRange.Validated(-2f, 2f).ThrowIfFail());
        Axis y = new Axis.Linear(AxisRange.Validated(0f, 2f).ThrowIfFail());
        PlotPlane.Mapped plane = PlotPlane.Mapped.Validated(x, y,
            static point => new Vector2(point.X + point.Y, point.Y),
            static point => new Vector2(point.X - point.Y, point.Y),
            static (_, _) => SKRect.Create(-2f, 0f, 6f, 2f)).ThrowIfFail();
        PlotFrame frame = plane.In(SKRect.Create(20f, 10f, 300f, 100f));

        Expect.Close(new SKPoint(245f, 35f), frame.Point(new Vector2(1f, 1.5f)), 1e-4f, static (want, got) => SKPoint.Distance(want, got));
        Expect.Close(new Vector2(1f, 1.5f), Assert.Single(frame.At(new SKPoint(245f, 35f)).ToSeq()), 1e-4f, static (want, got) => Vector2.Distance(want, got));
    }

    // --- [DISTRIBUTIONS]

    [Fact]
    public void EachBoundarySampleBelongsOnlyToTheBinItCloses()
        => Gen.Int[-2, 6].Array[0, 64].Sample(static halves => {
            float[] values = [0f, 1f, 1f, 2f, float.NaN, float.PositiveInfinity, .. halves.Select(static half => half / 2f)];
            Series series = Series.Histogram(new Key.Ordinal(0), "Reading", new Samples(values), Some<Seq<float>>([0f, 1f, 2f])).ThrowIfFail();

            Assert.Equal<float>([values.Count(static value => value is >= 0f and <= 1f), values.Count(static value => value is > 1f and <= 2f)],
                Assert.IsType<Figure.Bars>(series.Figure).Values.Values.ToArray());
        });

    private static readonly float[] s_reading = [0.5f];

    public static TheoryData<float[]> InvalidHistogramCuts => [new([0f]), new([0f, 0f, 1f]), new([1f, 0f]), new([0f, float.PositiveInfinity])];

    [Theory]
    [MemberData(nameof(InvalidHistogramCuts))]
    public void HistogramRefusesCutsThatCannotDefineOrderedFiniteBins(float[] cuts)
        => Expect.FailedReason(Series.Histogram(new Key.Ordinal(0), "Reading", new Samples(s_reading), Some(toSeq(cuts))), UIReason.Order);

    [Fact]
    public void AOneBinHistogramReachesAcrossItsBinAlone()
        => Gen.Int[-8, 8].Select(Gen.Int[1, 8]).Sample(static (low, width) => {
            Series series = Series.Histogram(new Key.Ordinal(0), "Reading", new Samples(new float[] { low + width / 2f }), Some<Seq<float>>([low, low + width])).ThrowIfFail();

            AxisRange reach = Assert.Single(series.Figure.Reached(PhysicalAxis.Horizontal).Range.ToSeq());

            Assert.Equal((float)low, reach.From);
            Assert.Equal((float)(low + width), reach.To);
        });

    [Fact]
    public void GaussianDensityNormalizesByBandwidthAndFiniteSampleCount() {
        float[] values = [-1f, 1f, float.NaN];
        const float Bandwidth = 0.5f;
        Series series = Series.Density(new Key.Ordinal(0), "Reading", new Samples(values), Factor.Validated(Bandwidth).ThrowIfFail(),
            AxisRange.Validated(-1f, 1f).ThrowIfFail(), count: 3).ThrowIfFail();
        ReadOnlySpan<float> actual = Assert.IsType<Figure.Curve>(series.Figure).Samples.Values.Span;

        float atSample = (1f + float.Exp(-8f)) / MathF.Sqrt(2f * MathF.PI);
        float between = 2f * float.Exp(-2f) / MathF.Sqrt(2f * MathF.PI);
        Expect.Close([atSample, between, atSample], actual, 1e-6f);
    }

    // --- [REGRESSION]

    [Fact]
    public void QuadraticRegressionKeepsLocalShapeAtALargeAbscissa() {
        const float Origin = 1_048_576f;
        Seq<Vector2> points = [new(Origin, 1f), new(Origin + 1f, 4f), new(Origin + 2f, 9f), new(Origin + 3f, 16f), new(Origin + 4f, float.NaN)];

        Series fit = Series.Regression(new Key.Ordinal(0), "Reading", points, order: 2).ThrowIfFail();

        Assert.Equal(25f, Assert.IsType<Figure.Graph>(fit.Figure).Function(Origin + 4f), tolerance: 1e-4f);
    }

    [Fact]
    public void RegressionRefusesAnOrderUnsupportedByDistinctAbscissas() {
        Seq<Vector2> points = [new(1f, 2f), new(1f, 3f), new(2f, 5f), new(2f, 7f)];

        Expect.FailedReason(Series.Regression(new Key.Ordinal(0), "Reading", points, order: 2), UIReason.Range);
    }

    [Fact]
    public void ABoxSummaryRefusesAnUpperQuartileBelowItsMedian() => Expect.FailedReason(Summary.Validated(1f, 2f, 4f, 3f, 5f), UIReason.Order);

    // --- [CHARTS]

    [Fact]
    public void SteppingPastTheLastFiniteSampleSettlesBackOnIt() {
        Figure curve = new Figure.Curve(new Samples(new float[] { 1f, float.NaN }));

        (int Index, Vector2 Value) settled = Assert.Single(curve.Stepped(Some((0, new Vector2(0f, 1f))), Some(1), 1).ToSeq());

        Assert.Equal((0, new Vector2(0f, 1f)), settled);
    }

    [Fact]
    public void OppositeStacksStartAtZeroAndShareOneUnitOfMagnitude()
        => Gen.Int[1, 40].Select(Gen.Int[1, 40]).Sample((above, below) => {
            Chart chart = new(new Series("First", new Figure.Bars(new Samples(new float[] { above, -below }))),
                new Series("Second", new Figure.Bars(new Samples(new float[] { -below, above })))) { Stacking = Stacking.Normalized };

            Mount mounted = ui.Open(chart.Grown(), new SKSize(480f, 280f));
            ChartDescription description = Assert.Single(mounted.Spoken[RasterFixture.Pane].Flattened.Choose(static node => node.Spoken.Chart));

            float total = above + below;
            Figure.Bars first = Assert.IsType<Figure.Bars>(description.Series[0].Figure);
            Figure.Bars second = Assert.IsType<Figure.Bars>(description.Series[1].Figure);
            Expect.Close([above / total, -below / total], first.Values.Values.Span, 1e-6f);
            Expect.Close([-below / total, above / total], second.Values.Values.Span, 1e-6f);
            Expect.Close([0f, 0f], Assert.IsType<Floor.Lower>(second.Floor).Samples.Values.Span, 1e-6f);
        }, iter: 16, threads: 1);

    [Fact]
    public void AccessibleAxesSkipUntitledGuidesAndKeepTheFirstTitleOnEachAxis() {
        Chart chart = new(new Series("Reading", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = PlotPlane.Cartesian.Unit,
            Guides = Some<Seq<Guide>>([
                new(PhysicalAxis.Vertical),
                new(PhysicalAxis.Horizontal) { Title = "Time" },
                new(PhysicalAxis.Vertical) { Edge = Fraction.MinValue, Title = "Temperature" },
                new(PhysicalAxis.Vertical) { Edge = Fraction.MaxValue, Title = "Pressure" },
            ]),
        };

        View drawn = chart.Drawn(ui.Context);
        ChartDescription description = Assert.Single(drawn.Spoken.Chart.ToSeq());

        Assert.Equal([Some("Time"), Some("Temperature")], description.Axes.Map(static axis => axis.Title));
    }

    [Fact]
    public void DraggingAChartHandleCommitsTheEditWithoutPanningTheChart() {
        PlotPlane plane = PlotPlane.Cartesian.Unit;
        Atom<Seq<Edit<UnitPoint>>> positions = Atom(Seq<Edit<UnitPoint>>());
        Atom<Seq<Edit<PlotPlane>>> navigation = Atom(Seq<Edit<PlotPlane>>());
        Chart chart = new(new Series("Reading", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = plane,
            Guides = Some(Seq<Guide>()),
            Navigation = new Bound<PlotPlane>(new Key.Ordinal(1), "Viewport", Some(plane), RasterFixture.Observe(navigation)) { Settable = true },
            Interaction = new Part.Drag<UnitPoint>(
                new Bound<UnitPoint>(new Key.Ordinal(2), "Point", Some(UnitPoint.Center), RasterFixture.Observe(positions)) { Settable = true },
                Grips.Point),
        };
        Mount mounted = ui.Open(chart.Grown(), new SKSize(400f, 280f));
        SKRect handle = Assert.Single(mounted.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.Handle).Frame;
        SKPoint from = new(handle.MidX, handle.MidY);
        SKPoint to = new(from.X + 48f, from.Y);

        _ = RasterFixture.Dispatch(mounted,
            (RasterFixture.Pointer(EditPhase.Begin, from), 0, None),
            (RasterFixture.Pointer(EditPhase.Preview, to), 30, None),
            (RasterFixture.Pointer(EditPhase.Commit, to), 60, None));

        UnitPoint committed = Assert.Single(positions.Value, static edit => edit.Phase == EditPhase.Commit).Change(UnitPoint.Center).ThrowIfFail();
        Assert.InRange((float)committed.X, 0.6f, 0.7f);
        Assert.Equal(0.5f, (float)committed.Y, tolerance: 1e-5f);
        Assert.Empty(navigation.Value);
    }

    // --- [RASTERIZATION]

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    public async Task ReversedLogGraphsPaintBothSidesOfAGapWithoutBridgingIt(int scale) {
        Axis horizontal = Axis.Log.Validated(AxisRange.Validated(256f, 1f).ThrowIfFail(), 2f).ThrowIfFail();
        PlotPlane.Cartesian plane = new(horizontal, new Axis.Linear(AxisRange.Validated(0f, 8f).ThrowIfFail()));
        Figure.Graph graph = new(AxisRange.Validated(0.5f, 512f).ThrowIfFail(), static value => {
            Assert.InRange(value, 1f, 256f);
            return value is >= 4f and <= 16f ? float.NaN : float.Log2(value);
        });

        using SKImage image = await RenderedAsync(graph, plane, new SKSizeI(128, 64), scale);
        using SKPixmap pixels = image.PeekPixels();

        Assert.True(Inked(pixels.GetPixelColor(48 * scale, 24 * scale)));
        Assert.True(Inked(pixels.GetPixelColor(112 * scale, 56 * scale)));
        Assert.False(Inked(pixels.GetPixelColor(80 * scale, 40 * scale)));
    }

    [Fact]
    public async Task ADecimatedCurveStillPaintsIsolatedExtremaAroundAMissingRun() {
        float[] values = [.. Enumerable.Range(0, 8_193).Select(static index => index switch {
            2_048 => 0.875f,
            6_144 => 0.25f,
            >= 3_072 and <= 5_120 => float.PositiveInfinity,
            _ => 0.5f,
        })];
        Figure.Curve curve = new(AxisRange.Unit, new Samples(values));

        using SKImage image = await RenderedAsync(curve, PlotPlane.Cartesian.Unit, new SKSizeI(64, 64), 1f);
        using SKPixmap pixels = image.PeekPixels();

        Assert.Contains(Enumerable.Range(14, 5), x => Inked(pixels.GetPixelColor(x, 9)));
        Assert.Contains(Enumerable.Range(46, 5), x => Inked(pixels.GetPixelColor(x, 47)));
        Assert.False(Inked(pixels.GetPixelColor(32, 32)));
    }

    [Fact]
    public void AMonotoneCurveDenserThanItsPixelsTracesInsideItsSampleHull() {
        const float Width = 1e-3f;
        Figure.Curve curve = new(AxisRange.Validated(0f, Width).ThrowIfFail(), new Samples(Enumerable.Range(0, 65).Select(static index => index / 64f).ToArray())) {
            Interpolation = Interpolation.Monotone,
        };
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(200f, 100f));
        (SKPoint first, SKPoint last) = (frame.Point(Vector2.Zero), frame.Point(new Vector2(Width, 1f)));
        SKRect hull = new SKRect(first.X, last.Y, last.X, first.Y).Standardized;

        using SKPath traced = Outline.Built(path => curve.Edges(path, frame, Pen.Hit));

        Expect.Close([hull.Left, hull.Top, hull.Right, hull.Bottom], [traced.Bounds.Left, traced.Bounds.Top, traced.Bounds.Right, traced.Bounds.Bottom], 1e-3f);
    }

    private Task<SKImage> RenderedAsync(Figure figure, PlotPlane plane, SKSizeI size, float scale) {
        StyleSheet strokes = new(HashMap((StyleRole.Series, ViewStyle.Unpainted with {
            Lengths = [(StyleLength.Stroke, new Metric.Points(4f))],
            Strokes = Seq(new Stroke(new ColorValue.Fixed(Css.Red))),
        })));
        View plot = new View.Plotted(plane, new Pinned(Vector2.Zero, new View.Mark(figure) { Style = new(StyleRole.Series) })) {
            Style = Look.None with { Rules = strokes },
        }.Grown();
        SKRect bounds = SKRect.Create(size.Width, size.Height);
        return ui.Composed(plot, bounds).Image(ui.Format, scale)
            .RunAsync(TestContext.Current.CancellationToken).AsTask();
    }

    private static bool Inked(SKColor pixel) => pixel.Red > pixel.Green + 80 && pixel.Red > pixel.Blue + 80;
}
