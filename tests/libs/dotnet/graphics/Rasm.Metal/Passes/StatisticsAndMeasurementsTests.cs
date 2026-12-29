using System.Drawing;
using System.Globalization;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StatisticsAndMeasurementsTests {
    private static readonly UnitRect s_left = new(UnitPoint.Start, UnitPoint.Bottom);
    private static readonly PixelExtent s_pair = PixelExtent.Validated(2, 1).ThrowIfFail();
    private static readonly Picture s_blank = TextureSamples.Pass(PixelSamples.Create(8, 8, Vector4.Zero), PixelExtent.Validated(8, 8).ThrowIfFail());

    // --- [STATISTICS]

    public static TheoryData<FrameStatistic, float> GrayLevels { get; } = new() {
        { FrameStatistic.White, 2f },
        { FrameStatistic.LogMean, -2f / 3f },
        { FrameStatistic.LogMinimum, -2f },
        { FrameStatistic.LogMaximum, 1f },
    };

    [Theory]
    [MemberData(nameof(GrayLevels), DisableDiscoveryEnumeration = true)]
    public void LuminanceStatisticsUseStraightLightAndExcludeUncoveredPixels(FrameStatistic statistic, float expected) {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        Vector4[] pixels = [new(new Vector3(0.125f), 0.5f), new(new Vector3(0.5f), 1f), Vector4.Zero, new(new Vector3(0.5f), 0.25f)];
        Picture source = TextureSamples.Pass(pixels, extent);

        Vector4 measured = TestHost.Renderer.Measured(source.Read(new Measurement.Luminance(statistic))).Run();

        Assert.Equal(expected, measured.X, 1e-5f);
    }

    public static TheoryData<FrameStatistic, float, float, float> OneSidedLevels { get; } = new() {
        { FrameStatistic.LogMinimum, 2f, 4f, 1f },
        { FrameStatistic.LogMaximum, 0.25f, 0.5f, -1f },
    };

    [Theory]
    [MemberData(nameof(OneSidedLevels), DisableDiscoveryEnumeration = true)]
    public void LogExtremesSkipUncoveredTexelsWhenEveryCoveredLevelSitsOnOneSideOfZero(FrameStatistic statistic, float first, float last, float expected) {
        Picture source = TextureSamples.Pass([new(new Vector3(first), 1f), Vector4.Zero, new(new Vector3(last), 1f)], PixelExtent.Validated(3, 1).ThrowIfFail());

        Assert.Equal(expected, TestHost.Renderer.Measured(source.Read(new Measurement.Luminance(statistic))).Run().X, 1e-5f);
    }

    [Fact]
    public void MeanColorUsesEachCoveredTexelOnceRegardlessOfOpacity() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        Vector4[] pixels = [new(0.25f, 0.125f, 0.0625f, 0.5f), Vector4.Zero, new(0.25f, 0.75f, 1f, 1f)];
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelStatistics measured = TestHost.Renderer.Measured(source.Read(new Measurement.Statistics())).Run();

        Expect.Close(new Vector3(0.375f, 0.5f, 0.5625f), measured.Mean.AsVector3(), 1e-5);
        Assert.Equal(2, measured.Count);
        Assert.Equal(2f / 3f, (float)measured.Share, 1e-5f);
    }

    public static TheoryData<Reading<Unit>> UncoveredReadings { get; } = [
        s_blank.Read(new Measurement.Statistics()).Map(static _ => unit),
        s_blank.Read(new Measurement.Luminance(FrameStatistic.MeanColor)).Map(static _ => unit),
        s_blank.Read(new Measurement.Percentiles(Fraction.MinValue, Fraction.MaxValue)).Map(static _ => unit),
        s_blank.Opaque.Read(new Measurement.Statistics { Region = new UnitRect(UnitPoint.Center, UnitPoint.Clamped(new Vector2(0.51f, 1f))) }).Map(static _ => unit),
        s_blank.Opaque.Read(new Measurement.Statistics { Region = new UnitRect(UnitPoint.Center, UnitPoint.Clamped(new Vector2(1f, 0.51f))) }).Map(static _ => unit),
        TextureSamples.Pass([Vector4.One, Vector4.Zero], s_pair).Read(new Measurement.Difference(TextureSamples.Pass([Vector4.Zero, Vector4.One], s_pair))).Map(static _ => unit),
    ];

    [Theory]
    [MemberData(nameof(UncoveredReadings), DisableDiscoveryEnumeration = true)]
    public async Task AReadingWithoutACoveredPixelIsRefusedAndAnOptionalOneIsNone(Reading<Unit> reading) {
        _ = await Expect.FailReasonAsync(TestHost.Renderer.Measured(reading), ImagingReason.NoSamples);
        Assert.True((await TestHost.Renderer.Measured(reading.ToOption()).RunAsync(TestContext.Current.CancellationToken)).IsNone);
    }

    [Fact]
    public void ClippingIncludesTheHighThresholdAndExcludesTheLowThresholdAndUncoveredPixels() {
        PixelExtent extent = PixelExtent.Validated(6, 1).ThrowIfFail();
        Vector4[] pixels = [
            new(0.125f, 0.25f, 0.75f, 1f), new(0.75f, 0.875f, 0.875f, 1f),
            new(0.4375f, 0.0625f, 0.5f, 0.5f), new(0.5f, 0.125f, 0.5f, 1f), new(0.5f, 0.875f, 0.5f, 1f), Vector4.Zero,
        ];
        Picture source = TextureSamples.Pass(pixels, extent);

        ClippedPixels measured = TestHost.Renderer.Measured(source.Read(new Measurement.Clipping(new LevelRange(0.25f, 0.75f)))).Run();

        Assert.Equal(5, measured.Count);
        Expect.Close([new Vector4(1f, 2f, 0f, 3f) / 5f, new Vector4(2f, 2f, 3f, 4f) / 5f], [measured.Below, measured.Above], 1e-5f);
    }

    [Fact]
    public void ComparisonNormalizesStraightColorErrorOverMutuallyCoveredTexels() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([
            new(0.25f, 0.0625f, 0.125f, 0.25f), new(0f, 0.125f, 0f, 0.5f), new(0.5f, 0.25f, 0f, 0f), Vector4.One,
        ], extent);
        Picture reference = TextureSamples.Pass([
            new(0.25f, 0.125f, 0.5f, 0.5f), new(0f, 0.5f, 0f, 1f), new(0.25f, 0.25f, 0.25f, 1f), new(0.25f, 0f, 0.5f, 0f),
        ], extent);

        PictureDifference difference = TestHost.Renderer.Measured(source.Read(new Measurement.Difference(reference))).Run();

        Assert.Equal(10d * double.Log10(32d / 3d), difference.Psnr, 1e-5d);
        Assert.Equal(Some(0.6d), difference.Nrmse.Map(static error => double.Round(error, 6, MidpointRounding.ToEven)));
        Assert.Equal(new Vector2(0.125f, 0.5f), difference.Place.Vector);
    }

    [Fact]
    public void ReachRestrictsTheHotspotWithoutCroppingTheStatistics() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.One, Vector4.UnitW, Vector4.UnitW, Vector4.UnitW,
            Vector4.UnitW, new(0.25f, 0.25f, 0.25f, 0.5f), Vector4.UnitW, Vector4.UnitW], extent);
        Picture reference = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        Measurement.Difference meter = new(reference) { Interior = new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing) };
        PictureDifference reach = TestHost.Renderer.Measured(source.Read(meter)).Run();

        Assert.Equal(1f, reach.Quantile, 1e-5f);
        Assert.Equal(1.5f / 8f, reach.Mean, 1e-5f);
        Assert.Equal(0.5f, reach.Peak, 1e-5f);
        Assert.Equal(new Vector2(5.5f / 8f, 0.5f), reach.Place.Vector);
    }

    [Fact]
    public void IdenticalStraightColorsHaveNoPreferredHotspot() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(4, 2, static _ => new Vector4(0.25f)), extent);
        Picture reference = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);

        Assert.Equal(new PictureDifference(UnitPoint.Center, 0f, 0f, 0f) { Psnr = double.PositiveInfinity, Nrmse = Some(0d) },
            TestHost.Renderer.Measured(source.Read(new Measurement.Difference(reference) { Quantile = Fraction.Create(0.95f) })).Run());
    }

    [Fact]
    public void PaletteReportsCoveredAreaAndDoesNotGiveBlankPixelsAColor() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X switch {
            < 3 => new Vector4(1f, 0f, 0f, 1f),
            < 12 => new Vector4(0f, 0f, 1f, 1f),
            _ => Vector4.Zero,
        });
        Picture source = TextureSamples.Pass(pixels, extent);

        Palette measured = TestHost.Renderer.Measured(source.Read(new Measurement.Palette(2))).Run();

        Assert.Collection(measured.Colors,
            static blue => {
                Assert.Equal(0.75f, blue.Share, 1e-4f);
                Expect.Close(Vector3.UnitZ, Gamut.StandardRgb.Linear(blue.Color).AsVector3(), 1e-3);
            },
            static red => {
                Assert.Equal(0.25f, red.Share, 1e-4f);
                Expect.Close(Vector3.UnitX, Gamut.StandardRgb.Linear(red.Color).AsVector3(), 1e-3);
            });
    }

    // --- [RANKS]

    [Fact]
    public void ToneExtremesStayInTheirOwnTilesAndIgnoreTransparentPixels() {
        static Vector4 Gray(float level) => new(new Vector3(level), 1f);
        Picture source = TextureSamples.Pass([
            Vector4.Zero, new(0.125f, 0.125f, 0.125f, 0.5f), Gray(0f), Gray(1f), Vector4.Zero, Vector4.Zero,
            Gray(0.5f), Gray(2f), Gray(0.25f), Gray(0.75f), Gray(0.375f), Vector4.Zero,
        ], PixelExtent.Validated(6, 2).ThrowIfFail());

        ReadOnlyMemory2D<Option<LevelRange>> measured = TestHost.Renderer.Measured(
            source.Read(new Measurement.Tones(PixelExtent.Validated(3, 2).ThrowIfFail(), Fraction.MinValue, Fraction.MaxValue))).Run();

        Assert.True(measured.Span[0, 2].IsNone);
        Expect.Close([0.25f, 0.25f, 0f, 1f, 0.5f, 1f, 0.25f, 0.75f, 0.375f, 0.375f],
            [.. toSeq(measured.Span.ToArray().Cast<Option<LevelRange>>()).Somes().Bind(static cell => Seq(cell.Low, cell.High))], 1e-5f);
    }

    [Fact]
    public void PercentilesAnswerEachShareByTheNearestRankOfTheCoveredPixelsInItsOwnPlace() {
        PixelExtent extent = PixelExtent.Validated(5, 2).ThrowIfFail();
        Picture source = TextureSamples.Pass([
            new(2f, 0f, 1f, 1f), Vector4.Zero, new(0.125f, 0f, 0f, 1f), new(0.5f, 1f, 0f, 0.5f), new(0.25f, 0f, 0f, 1f),
            new(0.25f, 0.375f, 0f, 0.5f), new(0f, 0f, 4f, 1f), new(0f, 0f, 1f, 1f), new(0f, 0f, 3f, 1f), Vector4.Zero,
        ], extent);

        Seq<float> measured = TestHost.Renderer.Measured(source.Read(
            new Measurement.Percentiles(Fraction.MaxValue, Fraction.MinValue, Fraction.Create(0.75f), Fraction.Create(0.25f), Fraction.Half) { Measure = PixelMeasure.Peak })).Run();

        Expect.Close([4f, 0.125f, 2f, 0.25f, 1f], [.. measured], 1e-5f);
    }

    // --- [REGIONS]

    [Fact]
    public void ARegionOfOneTexelIsMeteredInStopsOverMiddleGrayWithoutItsNeighbors() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p is { X: 4, Y: 4 } ? new Vector4(new Vector3(0.36f), 1f) : Vector4.One);
        Picture source = TextureSamples.Pass(pixels, extent);
        Measurement.Statistics meter = new() {
            Region = new UnitRect(UnitPoint.Center, UnitPoint.Clamped(new Vector2(0.625f))), Stops = true,
            Darkest = Fraction.Clamped(0.1f), Lightest = Fraction.Clamped(0.1f), Centered = Fraction.Half,
        };

        PixelStatistics measured = TestHost.Renderer.Measured(source.Read(meter)).Run();

        Assert.Equal(1f, measured.Mean.W, 1e-5f);
    }

    [Fact]
    public void ColorTemperatureOfANeutralWindowIgnoresItsWarmSurroundings() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Rectangle window = new(5, 1, 2, 2);
        Picture source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, p => window.Contains(p.X, p.Y) ? Vector4.One : new Vector4(1f, 0.35f, 0.08f, 1f)), extent);

        PixelStatistics measured = TestHost.Renderer.Measured(source.Read(new Measurement.Statistics { Region = extent.Area(window) })).Run();

        Assert.InRange(Gamut.StandardRgb.Temperature(measured.Mean.AsVector3()).ThrowIfFail().Cct, 6400d, 6600d);
    }

    public static TheoryData<Measurement.Statistics, Vector3> ChromaticBands { get; } = new() {
        { new() { Region = s_left }, new(0.75f, 0.25f, 0.25f) },
        { new() { Region = s_left, LightPower = 1f, ChromaPower = 1f }, Vector3.UnitX },
        { new() { Region = new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing), LightPower = 1f, Offset = -0.5f }, Vector3.One },
        { new(PixelMeasure.Spread, PixelMeasure.Spread, PixelMeasure.Spread), new(0.25f) },
    };

    [Theory]
    [MemberData(nameof(ChromaticBands), DisableDiscoveryEnumeration = true)]
    public void EachChromaticBandNormalizesByItsOwnWeightAndArea(Measurement.Statistics band, Vector3 expected) {
        Picture source = TextureSamples.Pass([new(0.5f, 0f, 0f, 0.5f), new(0.5f, 0.5f, 0.5f, 1f), Vector4.One, Vector4.UnitW], PixelExtent.Validated(4, 1).ThrowIfFail());

        Expect.Close(expected, TestHost.Renderer.Measured(source.Read(band)).Run().Mean.AsVector3(), 1e-5d);
    }

    [Fact]
    public void ChartReadbackAveragesEachPatchAtItsPlacedCoordinatesInRowMajorOrder() {
        PixelExtent extent = PixelExtent.Validated(16, 14).ThrowIfFail();
        FrameQuad quad = FrameQuad.Validated(new(2f, 4f), new(14f, 4f), new(14f, 12f), new(2f, 12f)).ThrowIfFail();
        ChartPlacement placement = ChartPlacement.Validated(ColorChart.ColorCheckerClassic, quad, 1f).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X, p.Y, p.X * p.Y, 1f));
        Picture source = TextureSamples.Pass(pixels, extent);

        ChartSamples measured = TestHost.Renderer.Measured(source.Read(new Measurement.Patches(placement))).Run();

        Assert.Equal(24, measured.Patches.Count);
        Expect.Close(new Vector3(2.5f, 4.5f, 11.25f), measured.Patches[0], 1e-5);
        Expect.Close(new Vector3(12.5f, 4.5f, 56.25f), measured.Patches[5], 1e-5);
        Expect.Close(new Vector3(2.5f, 6.5f, 16.25f), measured.Patches[6], 1e-5);
    }

    // --- [SCOPES]

    [Fact]
    public void HistogramCountsStraightCoveredChannelsInStopBinsAboveUnity() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Vector4[] pixels = [new(0.2f, 0.55f, 2f, 1f), new(1f, 0.2f, 4f, 1f), new(3f, 2f, 5f, 0f), new(1f, 0.275f, 0.275f, 0.5f)];
        Picture source = TextureSamples.Pass(pixels, extent);
        HistogramScale scale = HistogramScale.Highlights(4, 2).ThrowIfFail();

        Seq<ReadOnlyMemory<uint>> measured = TestHost.Renderer.Measured(source.Read(new Measurement.Histogram(scale))).Run();

        uint[][] expected = [
            [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0],
            [1, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
            [0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1],
            [0, 0, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        ];
        Assert.Equal(expected, measured.Select(static plane => plane.ToArray()), static (want, actual) => want.AsSpan().SequenceEqual(actual));
    }

    [Fact]
    public void WaveformKeepsHorizontalPositionAndOmitsUncoveredPixels() {
        Vector4[] pixels = [
            new(new Vector3(0.375f), 1f), Vector4.Zero, new(new Vector3(0.875f), 1f), new(new Vector3(0.625f), 1f),
            new(new Vector3(0.375f), 1f), new(new Vector3(0.375f), 1f), Vector4.Zero, new(new Vector3(0.875f), 1f),
        ];
        Picture source = TextureSamples.Pass(pixels, PixelExtent.Validated(4, 2).ThrowIfFail());

        Seq<ReadOnlyMemory2D<float>> measured = TestHost.Renderer.Measured(source.Read(new Measurement.Scope(new VideoScope.Waveform(PixelExtent.Validated(2, 4).ThrowIfFail())))).Run();

        Assert.Equal(4, measured.Count);
        Assert.All(measured.Map(static float[] (plane) => [.. plane.Span]), static cells => Assert.Equal([0f, 0f, 3f, 0f, 0f, 1f, 0f, 2f], cells));
    }

    public static TheoryData<VideoScope, Vector4[], (int Row, int Column, float Count)[]> Primaries { get; } = new() {
        {
            new VideoScope.Chromaticity(PixelExtent.Validated(20, 10).ThrowIfFail(), ColorEncoding.Linear(Gamut.StandardRgb)),
            [new(1f, 0f, 0f, 1f), new(0.125f, 0f, 0f, 0.5f), Vector4.Zero, Vector4.UnitW], [(3, 12, 2f)]
        },
        {
            VideoScope.Vectorscope.Validated(PixelExtent.Validated(20, 10).ThrowIfFail(), YbrConfiguration.Rec709, 1f).ThrowIfFail(),
            [new(0.75f, 0f, 0f, 1f), Vector4.Zero, new(0f, 0f, 0.55f, 1f), Vector4.Zero], [(4, 15, 1f), (8, 8, 1f)]
        },
    };

    [Theory]
    [MemberData(nameof(Primaries), DisableDiscoveryEnumeration = true)]
    public void AScopePlotsEachCoveredPrimaryWhereItsStandardPutsIt(VideoScope scope, Vector4[] pixels, (int Row, int Column, float Count)[] marks) {
        Picture source = TextureSamples.Pass(pixels, PixelExtent.Validated(4, 1).ThrowIfFail());

        ReadOnlyMemory2D<float> plane = Assert.Single(TestHost.Renderer.Measured(source.Read(new Measurement.Scope(scope))).Run());

        Assert.Equal(marks, Enumerable.Range(0, 200).Select(at => (Row: at / 20, Column: at % 20, Count: plane.Span[at / 20, at % 20])).Where(static mark => mark.Count > 0f));
    }

    // --- [LIGHTING]

    [Theory]
    [InlineData(1f, 0f)]
    [InlineData(-1f, 0f)]
    [InlineData(0f, 1f)]
    [InlineData(0f, -1f)]
    public void LightingPointsTowardTheBrightEndOfARampWithoutCallingItBacklit(float right, float up) {
        PixelExtent wide = PixelExtent.Validated(192, 32).ThrowIfFail();
        PixelExtent extent = up is 0f ? wide : wide.Transposed;
        Picture source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, p => {
            float along = (right * (p.X + 0.5f) - up * (p.Y + 0.5f)) / wide.Width;
            return new Vector4(new Vector3(0.2f + 0.6f * (along < 0f ? 1f + along : along)), 1f);
        }), extent);

        MeasuredLighting measured = TestHost.Renderer.Measured(source.Read(new Measurement.Lighting())).Run();

        Assert.True(right * measured.Direction.X + up * measured.Direction.Y > 0.7f, measured.Direction.ToString(format: null, CultureInfo.InvariantCulture));
        Assert.InRange(measured.Backlight, float.NegativeInfinity, 1f);
    }
}
