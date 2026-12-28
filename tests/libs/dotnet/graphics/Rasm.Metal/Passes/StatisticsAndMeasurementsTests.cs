using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StatisticsAndMeasurementsTests {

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

    public static TheoryData<FrameStatistic, float[], float> OneSidedLevels { get; } = new() {
        { FrameStatistic.LogMinimum, [2f, 4f], 1f },
        { FrameStatistic.LogMaximum, [0.25f, 0.5f], -1f },
    };

    [Theory]
    [MemberData(nameof(OneSidedLevels), DisableDiscoveryEnumeration = true)]
    public void LogExtremesSkipUncoveredTexelsWhenEveryCoveredLevelSitsOnOneSideOfZero(FrameStatistic statistic, float[] levels, float expected) {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([new(new Vector3(levels[0]), 1f), Vector4.Zero, new(new Vector3(levels[1]), 1f)], extent);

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

    [Fact]
    public async Task MeanColorRefusesAFrameWithoutCoveredPixels() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.Zero, Vector4.Zero, Vector4.Zero, Vector4.Zero], extent);

        _ = await Expect.FailReasonAsync(TestHost.Renderer.Measured(source.Read(new Measurement.Statistics())), ImagingReason.NoSamples);
        Assert.True((await TestHost.Renderer.Measured(source.Read(new Measurement.Statistics()).ToOption()).RunAsync(TestContext.Current.CancellationToken)).IsNone);
    }

    [Fact]
    public void ASelectionDecidesWhichPixelsCountInEveryAnswerOfOneReading() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.One, new(0.5f, 0.5f, 0.5f, 1f), Vector4.UnitW, Vector4.UnitW], extent);
        Picture sky = TextureSamples.Pass([Vector4.One, Vector4.One, Vector4.UnitW, Vector4.UnitW], extent);

        (ClippedPixels clipped, PixelStatistics whole) = TestHost.Renderer.Measured((
                source.Read(new Measurement.Clipping(new LevelRange(0f, 1f)) { Within = sky }), source.Read(new Measurement.Statistics()))
            .Apply(static (clipped, whole) => (clipped, whole)).As()).Run();

        Assert.Equal((2, 0.5f), (clipped.Count, clipped.Either.W));
        Assert.Equal((4, 0.375f), (whole.Count, whole.Mean.W));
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

    // --- [REGIONS]

    [Theory]
    [InlineData(0.51f, 1f)]
    [InlineData(1f, 0.51f)]
    public async Task ARegionThatRoundsToNoTexelsIsRefused(float right, float bottom) {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One);
        Picture source = TextureSamples.Pass(pixels, extent);
        UnitRect region = new(UnitPoint.Center, UnitPoint.Clamped(new Vector2(right, bottom)));

        _ = await Expect.FailReasonAsync(TestHost.Renderer.Measured(source.Read(new Measurement.Statistics { Region = region })), ImagingReason.NoSamples);
    }

    [Fact]
    public void ARegionOfOneTexelIsMeteredInStopsOverMiddleGrayWithoutItsNeighbors() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p is { X: 4, Y: 4 } ? new Vector4(new Vector3(0.36f), 1f) : Vector4.One);
        Picture source = TextureSamples.Pass(pixels, extent);
        Measurement.Statistics meter = new() {
            Region = new UnitRect(UnitPoint.Center, UnitPoint.Clamped(new Vector2(0.625f))), Stops = true, Darkest = Fraction.Clamped(0.1f), Lightest = Fraction.Clamped(0.1f), Centered = Fraction.Half,
        };

        PixelStatistics measured = TestHost.Renderer.Measured(source.Read(meter)).Run();

        Assert.Equal(1f, measured.Mean.W, 1e-5f);
    }

    [Fact]
    public void ColorTemperatureOfANeutralWindowIgnoresItsWarmSurroundings() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Rectangle window = new(5, 1, 2, 2);
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, p => window.Contains(p.X, p.Y) ? Vector4.One : new Vector4(1f, 0.35f, 0.08f, 1f));
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelStatistics measured = TestHost.Renderer.Measured(source.Read(new Measurement.Statistics { Region = extent.Area(window) })).Run();

        Assert.InRange(Gamut.StandardRgb.Temperature(measured.Mean.AsVector3()).ThrowIfFail().Cct, 6400d, 6600d);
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
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelExtent plot = PixelExtent.Validated(2, 4).ThrowIfFail();
        Vector4[] pixels = [
            new(new Vector3(0.375f), 1f), Vector4.Zero, new(new Vector3(0.875f), 1f), new(new Vector3(0.625f), 1f),
            new(new Vector3(0.375f), 1f), new(new Vector3(0.375f), 1f), Vector4.Zero, new(new Vector3(0.875f), 1f),
        ];
        Picture source = TextureSamples.Pass(pixels, extent);

        Seq<ReadOnlyMemory2D<float>> measured = TestHost.Renderer.Measured(source.Read(new Measurement.Scope(new VideoScope.Waveform(plot)))).Run();

        float[] expected = [0f, 0f, 3f, 0f, 0f, 1f, 0f, 2f];
        Assert.Equal(4, measured.Count);
        Assert.All(measured.Map(static float[] (plane) => [.. plane.Span]), cells => Assert.Equal(expected, cells));
    }

    [Fact]
    public void ChromaticityKeepsOneChromaticityForACoveredPrimaryAtDifferentLightLevels() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelExtent plot = PixelExtent.Validated(20, 10).ThrowIfFail();
        Picture source = TextureSamples.Pass([new(1f, 0f, 0f, 1f), new(0.125f, 0f, 0f, 0.5f), Vector4.Zero, Vector4.UnitW], extent);
        VideoScope.Chromaticity kind = new(plot, ColorEncoding.Linear(Gamut.StandardRgb));

        Seq<ReadOnlyMemory2D<float>> measured = TestHost.Renderer.Measured(source.Read(new Measurement.Scope(kind))).Run();

        ReadOnlyMemory2D<float> plane = Assert.Single(measured);
        float[] cells = [.. plane.Span];
        Assert.Equal(2f, plane.Span[3, 12]);
        Assert.Equal(2f, cells.Sum());
    }

    [Fact]
    public void VectorscopePlacesRedAndBlueOnTheirRec709ChromaAxes() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelExtent plot = PixelExtent.Validated(20, 10).ThrowIfFail();
        Picture source = TextureSamples.Pass([new(0.75f, 0f, 0f, 1f), Vector4.Zero, new(0f, 0f, 0.55f, 1f)], extent);
        VideoScope.Vectorscope kind = VideoScope.Vectorscope.Validated(plot, YbrConfiguration.Rec709, 1f).ThrowIfFail();

        Seq<ReadOnlyMemory2D<float>> measured = TestHost.Renderer.Measured(source.Read(new Measurement.Scope(kind))).Run();

        ReadOnlyMemory2D<float> plane = Assert.Single(measured);
        float[] cells = [.. plane.Span];
        Assert.Equal(1f, plane.Span[8, 8]);
        Assert.Equal(1f, plane.Span[4, 15]);
        Assert.Equal(2f, cells.Sum());
    }

    // --- [LIGHTING]

    public static TheoryData<int, int, float[], Vector2, float> ThinFrames { get; } = new() {
        { 1, 1, [0.36f], Vector2.Zero, 0f },
        { 1, 4, [0.36f, 0.36f, 0.36f, 0.36f], Vector2.Zero, 0f },
        { 8, 1, [0.125f, 0.25f, 0.375f, 0.5f, 0.625f, 0.75f, 0.875f, 1f], Vector2.UnitX, 0f },
        { 1, 8, [1f, 0.875f, 0.75f, 0.625f, 0.5f, 0.375f, 0.25f, 0.125f], Vector2.UnitY, 0f },
        { 8, 1, [1f, 1f, 0.125f, 0.125f, 0.125f, 0.125f, 1f, 1f], Vector2.Zero, 3f },
    };

    [Theory]
    [MemberData(nameof(ThinFrames), DisableDiscoveryEnumeration = true)]
    public void LightComesFromTheBrightEndOfAThinFrameAndFromBehindWhereItsBorderOutshinesItsCenter(int width, int height, float[] levels, Vector2 toward, float backlight) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(width, height, p => new Vector4(new Vector3(levels[p.Index]), 1f)), extent);

        MeasuredLighting measured = TestHost.Renderer.Measured(source.Read(new Measurement.Lighting())).Run();

        Vector2 turned = new(measured.Direction.X, measured.Direction.Y);
        Assert.Equal(toward == Vector2.Zero, measured.TurnSpread.Degrees > 150);
        Expect.Close(turned.Length() * toward, toward == Vector2.Zero ? Vector2.Zero : turned, 1e-3);
        Assert.Equal(backlight, measured.Backlight, 0.02f);
    }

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
