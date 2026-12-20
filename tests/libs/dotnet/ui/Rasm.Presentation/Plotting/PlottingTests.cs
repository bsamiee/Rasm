using System.Numerics;
using CsCheck;
using NodaTime;
using Rasm.Testing;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Tests.Rendering;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Presentation.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlottingTests(RasterFixture ui) {

    // --- [AXES]

    public static TheoryData<Seq<(float Value, float Share)>, PresentationReason> InvalidStops
        => new() {
            { [(0f, 0f)], PresentationReason.Range },
            { [(0f, 0f), (float.NaN, 1f)], PresentationReason.Range },
            { [(0f, float.BitDecrement(0f)), (1f, 1f)], PresentationReason.Range },
            { [(0f, 0f), (1f, float.BitIncrement(1f))], PresentationReason.Range },
            { [(0f, 0f), (1f, 0f)], PresentationReason.Order },
            { [(0f, 0f), (0f, 1f)], PresentationReason.Order },
            { [(1f, 0f), (0f, 1f)], PresentationReason.Order },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidStops))]
    public void AlignmentRejectsStopsWithoutAFiniteOrderedInverseBeforeDrawing(Seq<(float Value, float Share)> stops, PresentationReason reason)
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
    public void TicksFarFromZeroStepByTheFirstNiceIntervalTheFloatGridResolves() {
        Axis.Linear axis = new(AxisRange.Validated(1e10f, 1e10f + 10_000f).ThrowIfFail());

        Assert.Equal<(float Value, bool Major)>([(1e10f, true), (10_000_002_048f, true), (10_000_004_096f, true), (10_000_006_144f, true), (10_000_008_192f, true),
            (10_000_010_240f, true)], axis.Ticks(0.001f));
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
    public void FiveMinuteTicksCoverBothPassesOfTheHourRepeatedAtFallBack() {
        Axis.Time axis = Axis.Time.Validated(AxisRange.Validated(0f, 3_600f).ThrowIfFail(),
            Instant.FromUtc(2026, 11, 1, 5, 30), DateTimeZoneProviders.Tzdb["America/New_York"]).ThrowIfFail();

        Seq<float> majors = axis.Ticks(0.05f).Filter(static tick => tick.Major).Map(static tick => tick.Value).Strict();

        Assert.Equal([0f, 300f, 600f, 900f, 1_200f, 1_500f, 1_800f, 2_100f, 2_400f, 2_700f, 3_000f, 3_300f, 3_600f], majors);
    }

    [Fact]
    public void AMinuteStraddlingFallBackStillCountsAsOneMinuteWhenChoosingTickSpacing() {
        Axis.Time axis = Axis.Time.Validated(AxisRange.Validated(0f, 3_600f).ThrowIfFail(),
            Instant.FromUtc(2026, 11, 1, 5, 59), DateTimeZoneProviders.Tzdb["America/New_York"]).ThrowIfFail();

        Assert.Equal(Enumerable.Range(0, 12).Select(static tick => 60f + 300f * tick),
            axis.Ticks(0.05f).Filter(static tick => tick.Major).Map(static tick => tick.Value));
    }

    [Fact]
    public void AnHourlyGridShiftsTheSkippedHourForwardOnALordHoweHalfHourJump() {
        Axis.Time axis = Axis.Time.Validated(AxisRange.Validated(0f, 12_600f).ThrowIfFail(),
            Instant.FromUtc(2026, 10, 3, 14, 30), DateTimeZoneProviders.Tzdb["Australia/Lord_Howe"]).ThrowIfFail();

        Assert.Equal<float>([0f, 3_600f, 5_400f, 9_000f, 12_600f], axis.Ticks(0.25f).Filter(static tick => tick.Major).Map(static tick => tick.Value));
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

        Expect.Close(new Vector2(120f, 35f), frame.Point(new Vector2(90f, 0.5f)), 1e-4f);
        Expect.Close(new Vector2(270f, 0.5f), Assert.Single(frame.At(new SKPoint(120f, 85f)).ToSeq()), 1e-4f);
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

        Expect.Close(new Vector2(245f, 35f), frame.Point(new Vector2(1f, 1.5f)), 1e-4f);
        Expect.Close(new Vector2(1f, 1.5f), Assert.Single(frame.At(new SKPoint(245f, 35f)).ToSeq()), 1e-4f);
    }

    // --- [DISTRIBUTIONS]

    [Fact]
    public void EachBoundarySampleBelongsOnlyToTheBinItCloses()
        => Gen.Int[-2, 6].Array[0, 64].Sample(static halves => {
            float[] values = [0f, 1f, 1f, 2f, float.NaN, float.PositiveInfinity, .. halves.Select(static half => half / 2f)];
            Series series = Series.Histogram(new Key.Ordinal(0), "Reading", new Samples(values), Some<Seq<float>>([0f, 1f, 2f])).ThrowIfFail();

            Assert.Equal([values.Count(static value => value is >= 0f and <= 1f), values.Count(static value => value is > 1f and <= 2f)],
                Assert.IsType<Figure.Bars>(series.Figure).Values.Values.ToArray());
        });

    public static TheoryData<float[]> InvalidHistogramCuts => [new([0f]), new([0f, 0f, 1f]), new([1f, 0f]), new([0f, float.PositiveInfinity])];

    [Theory]
    [MemberData(nameof(InvalidHistogramCuts))]
    public void HistogramRefusesCutsThatCannotDefineOrderedFiniteBins(float[] cuts)
        => Expect.FailedReason(Series.Histogram(new Key.Ordinal(0), "Reading", new Samples(cuts), Some(toSeq(cuts))), PresentationReason.Order);

    [Fact]
    public void AHistogramReachesExactlyAcrossItsBinsFromOneBinUp()
        => Gen.Int[-8, 8].Select(Gen.Int[1, 8], Gen.Int[1, 4]).Sample(static (low, width, bins) => {
            Seq<float> cuts = toSeq(Enumerable.Range(0, bins + 1).Select(index => (float)(low + index * width)));
            Series series = Series.Histogram(new Key.Ordinal(0), "Reading", new Samples(new float[] { low + width / 2f }), Some(cuts)).ThrowIfFail();

            AxisRange reach = Assert.Single(series.Figure.Reached(PhysicalAxis.Horizontal).Range.ToSeq());

            Assert.Equal(low, reach.From);
            Assert.Equal(low + bins * width, reach.To);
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

        Expect.FailedReason(Series.Regression(new Key.Ordinal(0), "Reading", points, order: 2), PresentationReason.Range);
    }

    [Theory]
    [InlineData(2f, 1f, 3f, 4f, 5f)]
    [InlineData(1f, 3f, 2f, 4f, 5f)]
    [InlineData(1f, 2f, 4f, 3f, 5f)]
    [InlineData(1f, 2f, 3f, 5f, 4f)]
    [InlineData(1f, 2f, 3f, 4f, float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity, 2f, 3f, 4f, 5f)]
    public void ABoxSummaryRefusesAQuartileOutOfOrderOrAnInfiniteBound(float minimum, float lower, float median, float upper, float maximum)
        => Expect.FailedReason(Summary.Validated(minimum, lower, median, upper, maximum), PresentationReason.Order);

    // --- [CHARTS]

    [Theory]
    [InlineData(5f)]
    [InlineData(-5f)]
    public void ASingleSampleCurveReachesOnlyItsOwnAbscissa(float value) {
        Figure curve = new Figure.Curve(AxisRange.Validated(3f, 7f).ThrowIfFail(), new Samples(new[] { value }));

        AxisRange reach = Assert.Single(curve.Reached(PhysicalAxis.Horizontal).Joined(Reach.Of(1f)).Range.ToSeq());

        Assert.Equal((1f, 3f), (reach.From, reach.To));
    }

    [Theory]
    [InlineData(new[] { 2f, 5f, float.NaN, float.NaN }, 1, 0, 1, 12f)]
    [InlineData(new[] { float.NaN, float.NaN, 5f, 2f }, -1, 1, 2, 14f)]
    public void SteppingPastAFiniteRunSettlesBackOnItsEdge(float[] values, int sign, int start, int index, float x) {
        AxisRange domain = AxisRange.Validated(10f, 16f).ThrowIfFail();
        Figure curve = new Figure.Curve(domain, new Samples(values));
        PlotPlane plane = PlotPlane.Cartesian.Unit with { X = new Axis.Linear(domain) };

        (int Index, Vector2 Value) settled = Assert.Single(curve.Walked(plane,
            new Bearing(PhysicalAxis.Horizontal, sign, Granularity.Page), Some((start, Vector2.Zero))).ToSeq());

        Assert.Equal((index, new Vector2(x, 5f)), settled);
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
        PlotPlane.Cartesian plane = PlotPlane.Cartesian.Unit;
        PlotPlane.Cartesian fitted = plane with { X = new Axis.Linear(AxisRange.Validated(-1f, 1f).ThrowIfFail()) };
        Atom<Seq<Edit<UnitPoint>>> positions = Atom(Seq<Edit<UnitPoint>>());
        Atom<Seq<Edit<PlotPlane>>> navigation = Atom(Seq<Edit<PlotPlane>>());
        Chart chart = new(new Series("Reading", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = fitted,
            Guides = Some(Seq<Guide>()),
            Navigation = new Bound<PlotPlane>(new Key.Ordinal(1), "Viewport", Some<PlotPlane>(plane), RasterFixture.Observe(navigation)) { Settable = true },
            Interaction = new Part.Drag<UnitPoint>(
                new Bound<UnitPoint>(new Key.Ordinal(2), "Point", Some(UnitPoint.Center), RasterFixture.Observe(positions)) { Settable = true },
                Grips.Point),
        };

        Assert.Equal(fitted, chart.Fitted.ThrowIfFail());
        Assert.Equal(plane, Assert.IsType<View.Plotted>(chart.Drawn(ui.Context)).Plane);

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
        Figure.Curve curve = new(AxisRange.Validated(0f, 1e-3f).ThrowIfFail(), new Samples(Enumerable.Range(0, 65).Select(static index => index / 64f).ToArray())) {
            Interpolation = Interpolation.Monotone,
        };
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(200f, 100f));

        using SKPath traced = Outline.Built(path => curve.Edges(path, frame, Pen.Hit));

        Expect.Close([0f, 0f, 0.2f, 100f], [traced.Bounds.Left, traced.Bounds.Top, traced.Bounds.Right, traced.Bounds.Bottom], 1e-3f);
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
