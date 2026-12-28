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
    public void ToneExtremesStayInTheirOwnTilesAndATileWithoutCoverHasNone() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.Zero, new(0.125f, 0.125f, 0.125f, 0.5f), Vector4.Zero, Vector4.Zero,
            new(0.5f, 0.5f, 0.5f, 1f), new(2f, 2f, 2f, 1f), new(0.25f, 0.25f, 0.25f, 1f), new(0.75f, 0.75f, 0.75f, 1f)], extent);

        ReadOnlyMemory2D<Option<LevelRange>> measured = TestHost.Renderer.Measured(
            source.Read(new Measurement.Tones(PixelExtent.Validated(2, 2).ThrowIfFail(), Fraction.MinValue, Fraction.MaxValue))).Run();

        Assert.True(measured.Span[0, 1].IsNone);
        Expect.Close([0.25f, 0.25f, 0.5f, 1f, 0.25f, 0.75f],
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
            new Measurement.Percentiles(Fraction.MaxValue, Fraction.MinValue, Fraction.Create(0.75f), Fraction.Create(0.25f), Fraction.Half) { Of = imaging_measure.peak })).Run();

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

    [Fact]
    public void LightOnAShapeTellsItsWayItsColorAndItsSurroundings() {
        const int Side = 64;
        PixelExtent extent = PixelExtent.Validated(Side, Side).ThrowIfFail();
        Vector3 toward = Vector3.Normalize(new Vector3(0.6f, 0.5f, 0.7f));
        (Vector3 lamp, Vector3 surround) = (new(0.8f, 0.5f, 0.3f), new(0.05f, 0.08f, 0.12f));
        Vector4[] facings = PixelSamples.Create(Side, Side, static p => {
            Vector2 at = new Vector2(p.X - 31.5f, 31.5f - p.Y) / 28.8f;
            return new Vector4(at, float.Sqrt(float.Max(1f - at.LengthSquared(), 0f)), 1f);
        });
        Picture source = TextureSamples.Pass([.. facings.Select(facing =>
            facing.Z > 0f ? new Vector4(float.Max(Vector3.Dot(facing.AsVector3(), toward), 0f) * lamp + surround, 1f) : Vector4.Zero)], extent);

        MeasuredLighting measured = TestHost.Renderer.Measured(source.Read(new Measurement.Lighting { Normals = Some(TextureSamples.Pass(facings, extent)) })).Run();

        Assert.True(Vector3.Dot(toward, measured.Direction) > 0.994f);
        Expect.Close(lamp, measured.Lamp, 0.08);
        Expect.Close(surround, measured.Surround, 0.03);
        Assert.True(measured.SizeSpread.Degrees < 45);
    }

    [Theory]
    [InlineData(0f, 0.5f, 1f)]
    [InlineData(0.5f, 1f, -1f)]
    public void APartOfAPictureTellsItsOwnLight(float left, float right, float toward) {
        PixelExtent extent = PixelExtent.Validated(192, 32).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(new Vector3(0.2f + int.Min(p.X, 191 - p.X) / 160f), 1f)), extent);

        MeasuredLighting measured = TestHost.Renderer.Measured(source.Read(new Measurement.Lighting {
            Region = new UnitRect(UnitPoint.Clamped(new Vector2(left, 0f)), UnitPoint.Clamped(new Vector2(right, 1f))),
        })).Run();

        Assert.True(toward * measured.Direction.X > 0.7f);
        Assert.True(measured.TurnSpread.Degrees < 45);
    }
}
