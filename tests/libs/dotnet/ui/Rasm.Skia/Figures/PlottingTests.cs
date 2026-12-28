using System.Globalization;
using System.Numerics;
using CsCheck;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using UnitsNet.Units;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Skia.Tests.Figures;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlottingTests(RasterFixture ui) {

    // --- [AXES]

    public static TheoryData<Seq<(float Value, float Share)>, SkiaReason> InvalidStops
        => new() {
            { [(0f, 0f)], SkiaReason.Range },
            { [(0f, 0f), (float.NaN, 1f)], SkiaReason.Range },
            { [(0f, float.BitDecrement(0f)), (1f, 1f)], SkiaReason.Range },
            { [(0f, 0f), (1f, float.BitIncrement(1f))], SkiaReason.Range },
            { [(0f, 0f), (1f, 0f)], SkiaReason.Order },
            { [(0f, 0f), (0f, 1f)], SkiaReason.Order },
            { [(1f, 0f), (0f, 1f)], SkiaReason.Order },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidStops))]
    public void AlignmentRejectsStopsWithoutAFiniteOrderedInverseBeforeDrawing(Seq<(float Value, float Share)> stops, SkiaReason reason)
        => Expect.FailedReason(Axis.Aligned.Validated(AxisRange.Unit, stops), reason);

    [Fact]
    public void AnAlignedAxisInterpolatesBothSidesOfAnUnevenStop()
        => Gen.Int[1, 15].Select(Gen.Int[1, 15]).Sample(static (progressStep, segmentStep) => {
            Axis basis = AxisRange.Validated(0f, 12f).ThrowIfFail();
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
            Axis axis = Axis.Continuous.Validated(domain, Scale.Free with { Curve = new ScaleCurve.Log(2d) }).ThrowIfFail();
            float expected = float.Exp2(lowestPower + (1f - share) * octaves);

            Assert.Equal(share, axis.Fraction(expected), tolerance: 1e-5f);
            Assert.Equal(1f, axis.Value(share) / expected, tolerance: 1e-5f);
        });

    [Fact]
    public void APlotUsesTheUsualScaleRangeEvenWhenItsDataExceedsThatRange() {
        Scale scale = Scale.Free.Within(-100d, 100d) with { Usual = Some((-4d, 12d)) };

        Axis axis = Axis.Over(scale)(DataExtent.Of(-70f, 90f)).ThrowIfFail();

        Assert.Equal(0.25f, axis.Fraction(0f), tolerance: 1e-6f);
        Assert.Equal(8f, axis.Value(0.75f), tolerance: 1e-6f);
    }

    public static TheoryData<Scale, (float From, float To), float, string[]> LabelledScales
        => new() {
            { Scale.Angle, (0f, float.Tau), 0.2f, ["0°", "90°", "180°", "270°", "360°"] },
            { Scale.Of(new Notation.Time(NodaTime.Duration.FromSeconds(1))), (0f, 600f), 0.2f, ["0:00:00", "0:02:00", "0:04:00", "0:06:00", "0:08:00", "0:10:00"] },
            { Scale.Count, (0f, 3f), 0.1f, ["0", "1", "2", "3"] },
            { Scale.Of(LengthUnit.Millimeter) with { Curve = new ScaleCurve.Log() }, (1e-5f, 1e-3f), 0.3f, ["0.01 mm", "0.1 mm", "1 mm"] },
            { Scale.Free with { Curve = new ScaleCurve.Log(2d), Origin = 0.18d }, (0.045f, 0.72f), 0.2f, ["-2", "-1", "0", "+1", "+2"] },
            { Scale.Free with { Landmarks = [new Landmark(0.18d, "middle gray")] }, (0f, 1f), 0.25f, ["Middle gray", "0.5", "1.0"] },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(LabelledScales))]
    public void MajorTicksFallOnRoundValuesOfTheShownUnitCountedFromTheOrigin(Scale scale, (float From, float To) domain, float least, string[] labels) {
        Axis axis = Axis.Continuous.Validated(AxisRange.Validated(domain.From, domain.To).ThrowIfFail(), scale).ThrowIfFail();

        Func<float, string> written = axis.Formatter(new QuantityFormat(CultureInfo.InvariantCulture), least);

        Assert.Equal(labels, axis.Ticks(least).Filter(static tick => tick.Major).Map(tick => written(tick.Value)));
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
        Axis axis = AxisRange.Validated(1e10f, 1e10f + 10_000f).ThrowIfFail();

        Assert.Equal(Seq(1e10f, 10_000_002_048f, 10_000_004_096f, 10_000_006_144f, 10_000_008_192f, 10_000_010_240f).Map(static at => new Tick(at, Major: true)),
            axis.Ticks(0.001f));
    }

    [Fact]
    public void ASymmetricLogAxisStaysLinearAcrossMagnitudesFarBelowItsThreshold()
        => Gen.Int[1, 15].Sample(static sixteenths => {
            const float Depth = 1e-20f;
            float share = sixteenths / 16f;
            Axis axis = Axis.Continuous.Validated(AxisRange.Validated(0f, Depth).ThrowIfFail(), Scale.Free with { Curve = new ScaleCurve.SymmetricLog(1d) }).ThrowIfFail();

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
        Axis axis = Axis.Continuous.Validated(AxisRange.Validated(0f, float.MaxValue).ThrowIfFail(),
            Scale.Free with { Curve = new ScaleCurve.Periodic(float.MaxValue), Step = float.MaxValue / 4d }).ThrowIfFail();

        float[] shares = [.. axis.Ticks(0.25f).Map(static tick => tick.Value / float.MaxValue)];

        Expect.Close([0f, 0.25f, 0.5f, 0.75f], shares, 1e-6f);
    }

    // --- [PROJECTIONS]

    [Fact]
    public void PolarCoordinatesKeepACircularScaleInsideANonSquareFrame() {
        PlotPlane.Polar plane = new(Axis.Continuous.Validated(AxisRange.Validated(0f, 360f).ThrowIfFail(),
            Scale.Free with { Curve = new ScaleCurve.Periodic(360d) }).ThrowIfFail(), Some<Axis>(AxisRange.Unit));
        PlotFrame frame = plane.In(SKRect.Create(20f, 10f, 200f, 100f));

        Expect.Close(new Vector2(120f, 35f), frame.Point(new Vector2(90f, 0.5f)), 1e-4f);
        Expect.Close(new Vector2(270f, 0.5f), Assert.Single(frame.At(new SKPoint(120f, 85f)).ToSeq()), 1e-4f);
    }

    [Fact]
    public void AProjectedWorldOffsetSurvivesDataToScreenConversion() {
        Axis x = AxisRange.Validated(-2f, 2f).ThrowIfFail();
        Axis y = AxisRange.Validated(0f, 2f).ThrowIfFail();
        PlotPlane.Mapped plane = PlotPlane.Mapped.Validated(x, y,
            static point => new Vector2(point.X + point.Y, point.Y),
            static point => new Vector2(point.X - point.Y, point.Y),
            static (_, _) => SKRect.Create(-2f, 0f, 6f, 2f)).ThrowIfFail();
        PlotFrame frame = plane.In(SKRect.Create(20f, 10f, 300f, 100f));

        Expect.Close(new Vector2(245f, 35f), frame.Point(new Vector2(1f, 1.5f)), 1e-4f);
        Expect.Close(new Vector2(1f, 1.5f), Assert.Single(frame.At(new SKPoint(245f, 35f)).ToSeq()), 1e-4f);
    }

    // --- [GUIDES]

    [Fact]
    public void DraggingAReferenceLineOntoAnotherCommitsTheValueOfTheOther() {
        Atom<Seq<Edit<float>>> edits = Atom(Seq<Edit<float>>());
        ReferenceLine Line(uint key, float value)
            => new(new Bound<float>(new Key.Ordinal(key), "Threshold", Some(value), DrawnViews.Observe(edits)) { Settable = true });
        View plot = new View.Plotted(new PlotPlane.Cartesian(AxisRange.Validated(0f, 10f).ThrowIfFail(), AxisRange.Unit)) {
            Guides = [new Guide(PhysicalAxis.Horizontal) { References = [Line(1u, 4f), Line(2u, 8f)] }],
        }.Grown();

        Mount mounted = ui.Open(plot, new SKSize(400f, 280f));
        SKRect[] lines = [.. mounted.Accessibility[RasterFixture.Pane].Flattened.Filter(static node => node.Role == AccessibilityRole.Slider)
            .Map(static node => node.Frame).OrderBy(static frame => frame.MidX)];
        Assert.Equal(2, lines.Length);
        SKPoint from = new(lines[0].MidX, lines[0].MidY);
        SKPoint to = new(lines[1].MidX, lines[1].MidY);

        _ = RasterFixture.Dispatch(mounted,
            (RasterFixture.Pointer(EditPhase.Begin, from), 0, None),
            (RasterFixture.Pointer(EditPhase.Preview, to), 30, None),
            (RasterFixture.Pointer(EditPhase.Commit, to), 60, None));

        Assert.Equal(8f, Assert.Single(edits.Value, static edit => edit.Phase == EditPhase.Commit).Change(4f).ThrowIfFail(), tolerance: 1e-3f);
    }

    // --- [FIGURES]

    [Theory]
    [InlineData(2f, 1f, 3f, 4f, 5f)]
    [InlineData(1f, 3f, 2f, 4f, 5f)]
    [InlineData(1f, 2f, 4f, 3f, 5f)]
    [InlineData(1f, 2f, 3f, 5f, 4f)]
    [InlineData(1f, 2f, 3f, 4f, float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity, 2f, 3f, 4f, 5f)]
    public void ABoxSummaryRefusesAQuartileOutOfOrderOrAnInfiniteBound(float minimum, float lower, float median, float upper, float maximum)
        => Expect.FailedReason(FiveNumberSummary.Validated(minimum, lower, median, upper, maximum), SkiaReason.Order);

    [Theory]
    [InlineData(5f)]
    [InlineData(-5f)]
    public void ASingleSampleCurveReachesOnlyItsOwnAbscissa(float value) {
        Figure curve = new Figure.Curve(AxisRange.Validated(3f, 7f).ThrowIfFail(), new Samples(new[] { value }));

        AxisRange reach = Assert.Single(curve.Extent(PhysicalAxis.Horizontal).Joined(DataExtent.Of(1f)).Range.ToSeq());

        Assert.Equal((1f, 3f), (reach.From, reach.To));
    }

    [Theory]
    [InlineData(new[] { 2f, 5f, float.NaN, float.NaN }, 1, 0, 1, 12f)]
    [InlineData(new[] { float.NaN, float.NaN, 5f, 2f }, -1, 1, 2, 14f)]
    public void SteppingPastAFiniteRunSettlesBackOnItsEdge(float[] values, int sign, int start, int index, float x) {
        AxisRange domain = AxisRange.Validated(10f, 16f).ThrowIfFail();
        Figure curve = new Figure.Curve(domain, new Samples(values));
        PlotPlane plane = PlotPlane.Cartesian.Unit with { X = domain };

        DataPoint settled = Assert.Single(curve.Walked(plane,
            new Bearing(PhysicalAxis.Horizontal, sign, Granularity.Page), Some(new DataPoint(start, Vector2.Zero))).ToSeq());

        Assert.Equal(new DataPoint(index, new Vector2(x, 5f)), settled);
    }

    // --- [RASTERIZATION]

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    public async Task ReversedLogGraphsPaintBothSidesOfAGapWithoutBridgingIt(int scale) {
        Axis horizontal = Axis.Continuous.Validated(AxisRange.Validated(256f, 1f).ThrowIfFail(), Scale.Free with { Curve = new ScaleCurve.Log(2d) }).ThrowIfFail();
        PlotPlane.Cartesian plane = new(horizontal, AxisRange.Validated(0f, 8f).ThrowIfFail());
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
            Lengths = [(LengthProperty.Stroke, new StyleLength(4f))],
            Strokes = Seq(new Stroke(new ColorValue.Fixed(Css.Red))),
        })));
        View plot = new View.Plotted(plane, new Positioned(Vector2.Zero, new View.Mark(figure) { Style = StyleRole.Series })) {
            Style = ElementStyle.None with { Rules = strokes },
        }.Grown();
        SKRect bounds = SKRect.Create(size.Width, size.Height);
        return ui.Still(plot, bounds).Image(ui.Format, scale)
            .RunAsync(TestContext.Current.CancellationToken).AsTask();
    }

    private static bool Inked(SKColor pixel) => pixel.Red > pixel.Green + 80 && pixel.Red > pixel.Blue + 80;
}
