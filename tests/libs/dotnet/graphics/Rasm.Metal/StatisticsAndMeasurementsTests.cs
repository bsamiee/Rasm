using System.Drawing;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Wacton.Unicolour;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StatisticsAndMeasurementsTests {

    // --- [LUMINANCE_METERING_CLIPPING_TEMPERATURE]

    [Fact]
    public void LuminanceMeteringClippingComparisonAndTemperatureMatchCpuOracles() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] pixels = [.. Enumerable.Range(0, 64).Select(static i => new Vector4(0.2f + i % 8 * 0.1f, 0.3f, 0.4f, 1f))];
        PixelPass data = PassEncoderTests.Data(pixels, extent).Opaque;

        float expectedMeanR = pixels.Average(static p => p.X);
        MeasuredValue.Statistic meanColor = Assert.IsAssignableFrom<MeasuredValue.Statistic>(PassEncoder.Measure(data, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb)).Run());
        Assert.Equal(expectedMeanR, meanColor.Value.X, 1e-4f);
        Assert.Equal(0.3f, meanColor.Value.Y, 1e-4f);
        Assert.Equal(0.4f, meanColor.Value.Z, 1e-4f);

        float[] luminance = [.. pixels.Select(static pixel => Vector3.Dot(pixel.AsVector3(), Gamut.StandardRgb.Luminance))];
        Seq<(FrameStatistic Statistic, float Expected)> levels = [
            (FrameStatistic.White, luminance.Max()),
            (FrameStatistic.LogMean, luminance.Average(float.Log2)),
            (FrameStatistic.LogMaximum, float.Log2(luminance.Max())),
            (FrameStatistic.LogMinimum, float.Log2(luminance.Min())),
        ];
        levels.Iter(level => {
            MeasuredValue.Statistic measured = Assert.IsAssignableFrom<MeasuredValue.Statistic>(PassEncoder.Measure(data, new Measurement.Luminance(level.Statistic, Gamut.StandardRgb)).Run());
            Assert.Equal(level.Expected, measured.Value.X, 1e-4f);
        });

        PixelPass gray = PassEncoderTests.Data([.. Enumerable.Repeat(new Vector4(0.36f, 0.36f, 0.36f, 1f), 64)], extent).Opaque;
        MeasuredValue.Stops stops = Assert.IsAssignableFrom<MeasuredValue.Stops>(PassEncoder.Measure(gray, new Measurement.Metering(Metering.Validated(0f, 1f, 0f, Vector2.Zero, Vector2.One).ThrowIfFail(), Gamut.StandardRgb)).Run());
        Assert.Equal(-1f, stops.Value, 5e-2f);

        MeasuredValue.Clipped clipped = Assert.IsAssignableFrom<MeasuredValue.Clipped>(PassEncoder.Measure(data, new Measurement.Clipping(new LevelRange(0.25f, 0.75f))).Run());
        Assert.Equal(8, clipped.Below[0]);
        Assert.Equal(16, clipped.Above[0]);

        Vector4[] shifted = [.. pixels.Select(static p => p with { X = p.X + 0.1f })];
        MeasuredValue.Comparison comparison = Assert.IsAssignableFrom<MeasuredValue.Comparison>(PassEncoder.Measure(PassEncoderTests.Data(shifted, extent).Opaque, new Measurement.Comparison(data)).Run());
        Assert.Equal(10d * double.Log10(3d / 0.01d), comparison.Psnr, 0.1d);
        Assert.True(comparison.Nrmse.IsSome);

        PixelPass white = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.One, 64)], extent).Opaque;
        MeasuredValue.Cct cct = Assert.IsAssignableFrom<MeasuredValue.Cct>(PassEncoder.Measure(white, new Measurement.Temperature(Gamut.StandardRgb, None)).Run());
        Assert.InRange(cct.Value.Cct, 6400d, 6600d);

        PixelPass transparent = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.Zero, 64)], extent);
        Expect.FailedReason(PassEncoder.Measure(transparent, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb)).RunSafe(), ImagingReason.NoSamples);
    }

    [Theory]
    [InlineData(0.51f, 1f)]
    [InlineData(1f, 0.51f)]
    public void MeteringRejectsAWindowThatRoundsToNoTexels(float right, float bottom) {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelPass data = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.One, 64)], extent).Opaque;
        Metering meter = Metering.Validated(0f, 1f, 0f, new Vector2(0.5f), new Vector2(right, bottom)).ThrowIfFail();

        Expect.FailedReason(PassEncoder.Measure(data, new Measurement.Metering(meter, Gamut.StandardRgb)).RunSafe(), ImagingReason.NoSamples);
    }

    [Fact]
    public void MeteringReadsOneTexelAtAnOffset() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelPass data = PassEncoderTests.Data([.. Enumerable.Range(0, 64).Select(static index => index is 36 ? new Vector4(0.36f, 0.36f, 0.36f, 1f) : Vector4.One)], extent).Opaque;
        Metering meter = Metering.Validated(0f, 1f, 0f, new Vector2(0.5f), new Vector2(0.625f)).ThrowIfFail();

        MeasuredValue.Stops measured = Assert.IsAssignableFrom<MeasuredValue.Stops>(PassEncoder.Measure(data, new Measurement.Metering(meter, Gamut.StandardRgb)).Run());
        Assert.Equal(-1f, measured.Value, 1e-4f);
    }

    // --- [SCOPES_PALETTE_LIGHTING_PATCHES]

    [Theory]
    [InlineData(1, 1)]
    [InlineData(1, 4)]
    [InlineData(4, 1)]
    public void LightingHandlesEmptyDirectionalPartitions(int width, int height) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        Vector4 gray = new(0.36f, 0.36f, 0.36f, 1f);
        PixelPass data = PassEncoderTests.Data([.. Enumerable.Repeat(gray, width * height)], extent).Opaque;

        MeasuredValue.Lighting lighting = Assert.IsAssignableFrom<MeasuredValue.Lighting>(PassEncoder.Measure(data, new Measurement.Lighting(Gamut.StandardRgb, extent, 1)).Run());
        Assert.Equal(gray.X, lighting.MeanLuminance, 1e-4f);
        Assert.Equal(0f, lighting.Direction.Length(), 1e-4f);
        Assert.Equal(-1f, lighting.MeteredExposure, 1e-4f);
        Assert.False(lighting.Backlit);
    }

    [Fact]
    public void ScopesPaletteLightingAndChartPatchesMatchGroundTruth() {
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        Vector4[] split = [.. Enumerable.Range(0, 1024).Select(static i => i % 32 < 16 ? new Vector4(0.8f, 0.2f, 0.1f, 1f) : new Vector4(0.1f, 0.2f, 0.65f, 1f))];
        PixelPass data = PassEncoderTests.Data(split, extent).Opaque;
        Scope.Histogram histogram = Scope.Histogram.Validated(4, 2, Gamut.StandardRgb).ThrowIfFail();
        MeasuredValue.Counts counts = Assert.IsAssignableFrom<MeasuredValue.Counts>(PassEncoder.Measure(data, new Measurement.Scope(histogram)).Run());
        Assert.Equal([512f, 0f, 0f, 512f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f], counts.Planes[0].Span.GetRowSpan(0).ToArray());
        Assert.Equal([1024f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f], counts.Planes[1].Span.GetRowSpan(0).ToArray());
        Assert.Equal([512f, 0f, 512f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f], counts.Planes[2].Span.GetRowSpan(0).ToArray());

        Seq<(Scope Plot, int Planes)> plots = [
            (new Scope.Waveform(extent, Gamut.StandardRgb), 4),
            (Scope.Vectorscope.Validated(extent, YbrConfiguration.Rec709, 1f).ThrowIfFail(), 1),
            (new Scope.Chromaticity(extent, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear())), 1),
        ];
        plots.Iter(plot => {
            MeasuredValue.Counts plotted = Assert.IsAssignableFrom<MeasuredValue.Counts>(PassEncoder.Measure(data, new Measurement.Scope(plot.Plot)).Run());
            Assert.Equal(plot.Planes, plotted.Planes.Count);
            plotted.Planes.Iter(plane => Assert.Equal(split.Length, Enumerable.Range(0, plane.Height).Sum(row => plane.Span.GetRowSpan(row).ToArray().Sum()), 1e-4f));
        });

        MeasuredValue.Palette palette = Assert.IsAssignableFrom<MeasuredValue.Palette>(PassEncoder.Measure(data, new Measurement.Palette(2, None, Gamut.StandardRgb)).Run());
        Assert.Equal(2, palette.Entries.Count);
        Assert.Equal(1f, palette.Entries.Sum(static entry => entry.Share), 1e-3f);

        MeasuredValue.Lighting lighting = Assert.IsAssignableFrom<MeasuredValue.Lighting>(PassEncoder.Measure(data, new Measurement.Lighting(Gamut.StandardRgb, extent, 2)).Run());
        Assert.Equal(split.Average(static pixel => Vector3.Dot(pixel.AsVector3(), Gamut.StandardRgb.Luminance)), lighting.MeanLuminance, 1e-4f);

        ChartPlacement.Flat placement = ChartPlacement.Flat.Centered(ColorChart.ColorCheckerClassic, new RectangleF(0f, 0f, 32f, 32f), 0.8f, 0.5f).ThrowIfFail();
        MeasuredValue.Patches patches = Assert.IsAssignableFrom<MeasuredValue.Patches>(PassEncoder.Measure(PassEncoderTests.Data([.. Enumerable.Repeat(new Vector4(0.5f, 0.25f, 0.75f, 1f), 1024)], extent).Opaque, new Measurement.Patches(placement, Gamut.StandardRgb)).Run());
        Assert.Equal(24, patches.Samples.Patches.Count);
        Assert.Equal(0.5f, patches.Samples.Patches[0].X, 1e-3f);
        Assert.Equal(0.25f, patches.Samples.Patches[0].Y, 1e-3f);
        Assert.Equal(0.75f, patches.Samples.Patches[0].Z, 1e-3f);
    }
}
