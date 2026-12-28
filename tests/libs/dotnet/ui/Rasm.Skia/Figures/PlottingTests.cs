using System.Globalization;
using System.Numerics;
using CsCheck;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;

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
        => Expect.FailedReason(PlotPlane.Cartesian.Unit.X.Aligned(stops), reason);

    [Fact]
    public void AnAlignedAxisInterpolatesBothSidesOfAnUnevenStop()
        => Gen.Int[1, 15].Select(Gen.Int[1, 15]).Sample(static (progressStep, segmentStep) => {
            Axis basis = AxisRange.Validated(0f, 12f).ThrowIfFail();
            Axis start = basis.Aligned([(0f, 0f), (4f, 0.25f), (12f, 1f)]).ThrowIfFail();
            Axis end = basis.Aligned([(0f, 0f), (4f, 0.75f), (12f, 1f)]).ThrowIfFail();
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

    public static TheoryData<string, Instant, float, float, float[]> ClockChanges
        => new() {
            { "America/New_York", Instant.FromUtc(2026, 3, 7, 5, 0), 259_200f, 0.25f, [0f, 86_400f, 169_200f, 255_600f] },
            { "America/New_York", Instant.FromUtc(2026, 11, 1, 5, 30), 3_600f, 0.05f, [.. Enumerable.Range(0, 13).Select(static tick => 300f * tick)] },
            { "America/New_York", Instant.FromUtc(2026, 11, 1, 5, 59), 3_600f, 0.05f, [.. Enumerable.Range(0, 12).Select(static tick => 60f + 300f * tick)] },
            { "Australia/Lord_Howe", Instant.FromUtc(2026, 10, 3, 14, 30), 12_600f, 0.25f, [0f, 3_600f, 5_400f, 9_000f, 12_600f] },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(ClockChanges))]
    public void TicksStandAtRoundLocalTimesWhereAClockSkipsOrRepeatsPartOfADay(string zone, Instant origin, float seconds, float least, float[] majors) {
        Axis.Time axis = Axis.Time.Validated(AxisRange.Validated(0f, seconds).ThrowIfFail(), origin, DateTimeZoneProviders.Tzdb[zone]).ThrowIfFail();

        Assert.Equal(majors, axis.Ticks(least).Filter(static tick => tick.Major).Map(static tick => tick.Value));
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
    public void PeriodicTicksSplitATurnIntoFourEqualPartsWithoutRepeatingItsStart() {
        Axis turn = Axis.Continuous.Validated(AxisRange.Validated(0f, float.Tau).ThrowIfFail(), Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau) }).ThrowIfFail();

        float[] shares = [.. turn.Ticks(0.25f).Filter(static tick => tick.Major).Map(static tick => tick.Value / float.Tau)];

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

    // --- [FIGURES]

    [Theory]
    [InlineData(2f, 1f, 3f, 4f, 5f)]
    [InlineData(1f, 3f, 2f, 4f, 5f)]
    [InlineData(1f, 2f, 4f, 3f, 5f)]
    [InlineData(1f, 2f, 3f, 5f, 4f)]
    [InlineData(1f, 2f, 3f, 4f, float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity, 2f, 3f, 4f, 5f)]
    public void ABoxSummaryRefusesAQuartileOutOfOrderOrAnInfiniteBound(float minimum, float lower, float median, float upper, float maximum)
        => Expect.FailedReason(Figure.Box.Validated(0f, minimum, lower, median, upper, maximum), SkiaReason.Order);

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
        Figure.Curve graph = new(AxisRange.Validated(0.5f, 512f).ThrowIfFail(), static value => {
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

    // --- [LEGENDS]

    [Fact]
    public void ALegendLongerThanItsRoomKeepsItsRowsWholeAndScrollsToTheLast() {
        static Key Row(int index) => new Key.Ordinal((uint)index);
        SKSize room = new(200f, 120f);
        Mount start = ui.Open(new Legend(toSeq(Range(0, 40)).Map(static index => new LegendEntry(Row(index), string.Create(CultureInfo.InvariantCulture, $"Reading {index}")))), room);
        SKRect first = Framed(start, Row(0));

        Mount scrolled = Dispatch(start, (new InputEvent.Scroll(EditPhase.Step, new SKPoint(first.MidX, first.MidY), new Vector2(0f, -10_000f)) { Precise = true }, 10, None));

        Assert.True(first.Height > ui.Solved.Typed(TypeRole.Label).Size);
        Assert.InRange(Framed(scrolled, Row(39)).Bottom, first.Bottom, room.Height);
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
        return ui.Still(plot, bounds).Image(ui.Format, scale).RunAsync(TestContext.Current.CancellationToken).AsTask();
    }

    private static bool Inked(SKColor pixel) => pixel.Red > pixel.Green + 80 && pixel.Red > pixel.Blue + 80;
}
