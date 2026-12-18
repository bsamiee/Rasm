using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class StatisticsAndMeasurementsTests {
    public static TheoryData<FrameStatistic, float> GrayLevels { get; } = new() {
        { FrameStatistic.White, 2f },
        { FrameStatistic.LogMean, -2f / 3f },
        { FrameStatistic.LogMinimum, -2f },
        { FrameStatistic.LogMaximum, 1f },
    };

    public static TheoryData<FrameStatistic, float[], float> OneSidedLevels { get; } = new() {
        { FrameStatistic.LogMinimum, [2f, 4f], 1f },
        { FrameStatistic.LogMaximum, [0.25f, 0.5f], -1f },
    };

    public static TheoryData<int, int, float[], Vector2> ThinRamps { get; } = new() {
        { 8, 1, [0.125f, 0.25f, 0.375f, 0.5f, 0.625f, 0.75f, 0.875f, 1f], Vector2.UnitX },
        { 8, 1, [1f, 0.875f, 0.75f, 0.625f, 0.5f, 0.375f, 0.25f, 0.125f], -Vector2.UnitX },
        { 1, 8, [1f, 0.875f, 0.75f, 0.625f, 0.5f, 0.375f, 0.25f, 0.125f], Vector2.UnitY },
        { 1, 8, [0.125f, 0.25f, 0.375f, 0.5f, 0.625f, 0.75f, 0.875f, 1f], -Vector2.UnitY },
    };

    [Theory]
    [MemberData(nameof(GrayLevels), DisableDiscoveryEnumeration = true)]
    public void LuminanceStatisticsUseStraightLightAndExcludeUncoveredPixels(FrameStatistic statistic, float expected) {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        Vector4[] pixels = [new(new Vector3(0.125f), 0.5f), new(new Vector3(0.5f), 1f), Vector4.Zero, new(new Vector3(0.5f), 0.25f)];
        PixelPass source = TextureSamples.Pass(pixels, extent);

        MeasuredValue.Statistic measured = Assert.IsType<MeasuredValue.Statistic>(
            PassEncoder.Measure(source, new Measurement.Luminance(statistic, Gamut.StandardRgb)).Run());

        Assert.Equal(expected, measured.Value.X, 1e-5f);
    }

    [Theory]
    [MemberData(nameof(OneSidedLevels), DisableDiscoveryEnumeration = true)]
    public void LogExtremesSkipUncoveredTexelsWhenEveryCoveredLevelSitsOnOneSideOfZero(FrameStatistic statistic, float[] levels, float expected) {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([new(new Vector3(levels[0]), 1f), Vector4.Zero, new(new Vector3(levels[1]), 1f)], extent);

        MeasuredValue.Statistic measured = Assert.IsType<MeasuredValue.Statistic>(
            PassEncoder.Measure(source, new Measurement.Luminance(statistic, Gamut.StandardRgb)).Run());

        Assert.Equal(expected, measured.Value.X, 1e-5f);
    }

    [Fact]
    public void MeanColorUsesEachCoveredTexelOnceRegardlessOfOpacity() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        Vector4[] pixels = [new(0.25f, 0.125f, 0.0625f, 0.5f), Vector4.Zero, new(0.25f, 0.75f, 1f, 1f)];
        PixelPass source = TextureSamples.Pass(pixels, extent);

        MeasuredValue.Statistic measured = Assert.IsType<MeasuredValue.Statistic>(
            PassEncoder.Measure(source, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb)).Run());

        Expect.Close(new Vector3(0.375f, 0.5f, 0.5625f), measured.Value.AsVector3(), 1e-5);
    }

    [Fact]
    public async Task MeanColorRefusesAFrameWithoutCoveredPixels() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([Vector4.Zero, Vector4.Zero, Vector4.Zero, Vector4.Zero], extent);

        _ = await Expect.FailReasonAsync(PassEncoder.Measure(source, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb)), ImagingReason.NoSamples);
    }

    [Fact]
    public void ClippingIncludesTheHighThresholdAndExcludesTheLowThresholdAndUncoveredPixels() {
        PixelExtent extent = PixelExtent.Validated(6, 1).ThrowIfFail();
        Vector4[] pixels = [
            new(0.125f, 0.25f, 0.75f, 1f), new(0.75f, 0.875f, 0.875f, 1f),
            new(0.4375f, 0.0625f, 0.5f, 0.5f), new(0.5f, 0.125f, 0.5f, 1f), new(0.5f, 0.875f, 0.5f, 1f), Vector4.Zero,
        ];
        PixelPass source = TextureSamples.Pass(pixels, extent);

        MeasuredValue.Clipped measured = Assert.IsType<MeasuredValue.Clipped>(
            PassEncoder.Measure(source, new Measurement.Clipping(new LevelRange(0.25f, 0.75f))).Run());

        Assert.Equal([1, 2, 0], [.. measured.Below]);
        Assert.Equal([2, 2, 3], [.. measured.Above]);
        Assert.Equal(3, measured.BelowAny);
        Assert.Equal(4, measured.AboveAny);
    }

    [Fact]
    public void ComparisonUsesStraightColorAndNormalizesErrorByReferenceEnergy() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([new(0.25f, 0.0625f, 0.125f, 0.25f), new(0f, 0.125f, 0f, 0.5f)], extent);
        PixelPass reference = TextureSamples.Pass([new(0.25f, 0.125f, 0.5f, 0.5f), new(0f, 0.5f, 0f, 1f)], extent);

        MeasuredValue.Comparison difference = Assert.IsType<MeasuredValue.Comparison>(
            PassEncoder.Measure(source, new Measurement.Comparison(reference)).Run());

        Assert.Equal(10d * double.Log10(32d / 3d), difference.Psnr, 1e-5d);
        Assert.Equal(Some(0.6d), difference.Nrmse.Map(static error => double.Round(error, 6, MidpointRounding.ToEven)));
        Assert.Equal(new Vector4(0.5f, 0f, 0.5f, 1f), difference.Difference.View.Span[0, 0]);
        Assert.Equal(new Vector4(0f, 0.25f, 0f, 1f), difference.Difference.View.Span[0, 1]);
    }

    [Fact]
    public void ComparisonExcludesTexelsEitherFrameLeavesUncovered() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([new(0.25f, 0.0625f, 0.125f, 0.25f), new(0f, 0.125f, 0f, 0.5f), new(0.5f, 0.25f, 0f, 0f)], extent);
        PixelPass reference = TextureSamples.Pass([new(0.25f, 0.125f, 0.5f, 0.5f), new(0f, 0.5f, 0f, 1f), new(0.25f, 0.25f, 0.25f, 1f)], extent);

        MeasuredValue.Comparison difference = Assert.IsType<MeasuredValue.Comparison>(
            PassEncoder.Measure(source, new Measurement.Comparison(reference)).Run());

        Assert.Equal(10d * double.Log10(32d / 3d), difference.Psnr, 1e-5d);
        Assert.Equal(Some(0.6d), difference.Nrmse.Map(static error => double.Round(error, 6, MidpointRounding.ToEven)));
        Assert.Equal(Vector4.Zero, difference.Difference.View.Span[0, 2]);
    }

    [Theory]
    [InlineData(0.51f, 1f)]
    [InlineData(1f, 0.51f)]
    public async Task MeteringRejectsAWindowThatRoundsToNoTexels(float right, float bottom) {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One);
        PixelPass source = TextureSamples.Pass(pixels, extent);
        Metering meter = Metering.Validated(0f, 1f, 0f, new Vector2(0.5f), new Vector2(right, bottom)).ThrowIfFail();

        _ = await Expect.FailReasonAsync(PassEncoder.Measure(source, new Measurement.Metering(meter, Gamut.StandardRgb)), ImagingReason.NoSamples);
    }

    [Fact]
    public void AOneTexelMeteringWindowReadsItsOffsetAndIgnoresItsNeighbors() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p is { X: 4, Y: 4 } ? new Vector4(new Vector3(0.36f), 1f) : Vector4.One);
        PixelPass source = TextureSamples.Pass(pixels, extent);
        Metering meter = Metering.Validated(0f, 1f, 0f, new Vector2(0.5f), new Vector2(0.625f)).ThrowIfFail();

        MeasuredValue.Stops measured = Assert.IsType<MeasuredValue.Stops>(PassEncoder.Measure(source, new Measurement.Metering(meter, Gamut.StandardRgb)).Run());

        Assert.Equal(-1f, measured.Value, 1e-5f);
    }

    [Fact]
    public void ColorTemperatureOfANeutralWindowIgnoresItsWarmSurroundings() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Rectangle window = new(5, 1, 2, 2);
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, p => window.Contains(p.X, p.Y) ? Vector4.One : new Vector4(1f, 0.35f, 0.08f, 1f));
        PixelPass source = TextureSamples.Pass(pixels, extent);

        MeasuredValue.Cct measured = Assert.IsType<MeasuredValue.Cct>(
            PassEncoder.Measure(source, new Measurement.Temperature(Gamut.StandardRgb, Some(window))).Run());

        Assert.InRange(measured.Value.Cct, 6400d, 6600d);
    }

    [Fact]
    public void HistogramSeparatesChannelsAndUsesStopBinsAboveUnity() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Vector4[] pixels = [new(0.2f, 0.55f, 2f, 1f), new(1f, 0.2f, 4f, 1f), Vector4.Zero, new(1f, 0.275f, 0.275f, 0.5f)];
        PixelPass source = TextureSamples.Pass(pixels, extent);
        Scope.Histogram histogram = Scope.Histogram.Validated(4, 2, Gamut.StandardRgb).ThrowIfFail();

        MeasuredValue.Counts measured = Assert.IsType<MeasuredValue.Counts>(PassEncoder.Measure(source, new Measurement.Scope(histogram)).Run());

        float[][] expected = [
            [1f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f],
            [1f, 0f, 2f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f],
            [0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 1f],
            [0f, 0f, 2f, 1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f],
        ];
        Assert.Equal(expected, measured.Planes.Select(static plane => plane.Span.GetRowSpan(0).ToArray()), static (want, actual) => want.AsSpan().SequenceEqual(actual));
    }

    [Fact]
    public void WaveformKeepsHorizontalPositionAndOmitsUncoveredPixels() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelExtent plot = PixelExtent.Validated(2, 4).ThrowIfFail();
        Vector4[] pixels = [
            new(new Vector3(0.375f), 1f), Vector4.Zero, new(new Vector3(0.875f), 1f), new(new Vector3(0.625f), 1f),
            new(new Vector3(0.375f), 1f), new(new Vector3(0.375f), 1f), Vector4.Zero, new(new Vector3(0.875f), 1f),
        ];
        PixelPass source = TextureSamples.Pass(pixels, extent);

        MeasuredValue.Counts measured = Assert.IsType<MeasuredValue.Counts>(
            PassEncoder.Measure(source, new Measurement.Scope(new Scope.Waveform(plot, Gamut.StandardRgb))).Run());

        float[] expected = [0f, 0f, 3f, 0f, 0f, 1f, 0f, 2f];
        Assert.Equal(4, measured.Planes.Count);
        Assert.All(measured.Planes.Map(static float[] (plane) => [.. plane.Span]), cells => Assert.Equal(expected, cells));
    }

    [Fact]
    public void ChromaticityKeepsOneChromaticityForACoveredPrimaryAtDifferentLightLevels() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelExtent plot = PixelExtent.Validated(20, 10).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([new(1f, 0f, 0f, 1f), new(0.125f, 0f, 0f, 0.5f), Vector4.Zero, Vector4.UnitW], extent);
        Scope.Chromaticity kind = new(plot, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()));

        MeasuredValue.Counts measured = Assert.IsType<MeasuredValue.Counts>(PassEncoder.Measure(source, new Measurement.Scope(kind)).Run());

        ReadOnlyMemory2D<float> plane = Assert.Single(measured.Planes);
        float[] cells = [.. plane.Span];
        Assert.Equal(2f, plane.Span[3, 12]);
        Assert.Equal(2f, cells.Sum());
    }

    [Fact]
    public void VectorscopePlacesRedAndBlueOnTheirRec709ChromaAxes() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelExtent plot = PixelExtent.Validated(20, 10).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([new(0.75f, 0f, 0f, 1f), Vector4.Zero, new(0f, 0f, 0.55f, 1f)], extent);
        Scope.Vectorscope kind = Scope.Vectorscope.Validated(plot, YbrConfiguration.Rec709, 1f).ThrowIfFail();

        MeasuredValue.Counts measured = Assert.IsType<MeasuredValue.Counts>(PassEncoder.Measure(source, new Measurement.Scope(kind)).Run());

        ReadOnlyMemory2D<float> plane = Assert.Single(measured.Planes);
        float[] cells = [.. plane.Span];
        Assert.Equal(1f, plane.Span[8, 8]);
        Assert.Equal(1f, plane.Span[4, 15]);
        Assert.Equal(2f, cells.Sum());
    }

    [Fact]
    public void PaletteReportsCoveredAreaAndDoesNotGiveBlankPixelsAColor() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X switch {
            < 3 => new Vector4(1f, 0f, 0f, 1f),
            < 12 => new Vector4(0f, 0f, 1f, 1f),
            _ => Vector4.Zero,
        });
        PixelPass source = TextureSamples.Pass(pixels, extent);

        MeasuredValue.Palette measured = Assert.IsType<MeasuredValue.Palette>(
            PassEncoder.Measure(source, new Measurement.Palette(2, None, Gamut.StandardRgb)).Run());

        Assert.Collection(measured.Entries.OrderBy(static entry => entry.Share),
            static red => {
                Assert.Equal(0.25f, red.Share, 1e-4f);
                Expect.Close(Vector3.UnitX, red.Color, 1e-4);
            },
            static blue => {
                Assert.Equal(0.75f, blue.Share, 1e-4f);
                Expect.Close(Vector3.UnitZ, blue.Color, 1e-4);
            });
    }

    [Theory]
    [InlineData(1, 1)]
    [InlineData(1, 4)]
    [InlineData(4, 1)]
    public void LightingOnAThinUniformFrameDoesNotInventDirectionalLight(int width, int height) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        Vector4 gray = new(0.36f, 0.36f, 0.36f, 1f);
        PixelPass source = TextureSamples.Pass(PixelSamples.Create(width, height, _ => gray), extent);

        MeasuredValue.Lighting measured = Assert.IsType<MeasuredValue.Lighting>(
            PassEncoder.Measure(source, new Measurement.Lighting(Gamut.StandardRgb, extent, 1)).Run());

        Assert.Equal(0f, measured.Direction.Length(), 1e-4f);
        Assert.False(measured.Backlit);
    }

    [Theory]
    [MemberData(nameof(ThinRamps), DisableDiscoveryEnumeration = true)]
    public void LightingPointsTowardTheBrightEndOfAThinRampWithoutCallingItBacklit(int width, int height, float[] levels, Vector2 toward) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        PixelPass source = TextureSamples.Pass(PixelSamples.Create(width, height, p => new Vector4(new Vector3(levels[p.Index]), 1f)), extent);

        MeasuredValue.Lighting measured = Assert.IsType<MeasuredValue.Lighting>(
            PassEncoder.Measure(source, new Measurement.Lighting(Gamut.StandardRgb, extent, 1)).Run());

        Expect.Close(toward, Vector2.Normalize(measured.Direction), 1e-4);
        Assert.False(measured.Backlit);
    }

    [Fact]
    public void LightingCallsAThinFrameBacklitWhenItsBorderOutshinesItsCenter() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        float[] levels = [1f, 1f, 0.1f, 0.1f, 0.1f, 0.1f, 1f, 1f];
        PixelPass source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, p => new Vector4(new Vector3(levels[p.X]), 1f)), extent);

        MeasuredValue.Lighting measured = Assert.IsType<MeasuredValue.Lighting>(
            PassEncoder.Measure(source, new Measurement.Lighting(Gamut.StandardRgb, extent, 1)).Run());

        Assert.True(measured.Backlit);
        Assert.Equal(0f, measured.Direction.Length(), 1e-4f);
    }

    [Fact]
    public void ChartReadbackAveragesEachPatchAtItsPlacedCoordinatesInRowMajorOrder() {
        PixelExtent extent = PixelExtent.Validated(16, 14).ThrowIfFail();
        FrameQuad quad = FrameQuad.Validated(new(2f, 4f), new(14f, 4f), new(14f, 12f), new(2f, 12f)).ThrowIfFail();
        ChartPlacement.Flat placement = ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, quad, 1f).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X, p.Y, p.X * p.Y, 1f));
        PixelPass source = TextureSamples.Pass(pixels, extent);

        MeasuredValue.Patches measured = Assert.IsType<MeasuredValue.Patches>(
            PassEncoder.Measure(source, new Measurement.Patches(placement, Gamut.StandardRgb)).Run());

        Assert.Equal(24, measured.Samples.Patches.Count);
        Expect.Close(new Vector3(2.5f, 4.5f, 11.25f), measured.Samples.Patches[0], 1e-5);
        Expect.Close(new Vector3(12.5f, 4.5f, 56.25f), measured.Samples.Patches[5], 1e-5);
        Expect.Close(new Vector3(2.5f, 6.5f, 16.25f), measured.Samples.Patches[6], 1e-5);
    }
}
