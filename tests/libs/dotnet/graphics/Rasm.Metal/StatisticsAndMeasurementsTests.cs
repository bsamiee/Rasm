using System.Drawing;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Wacton.Unicolour;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class StatisticsAndMeasurementsTests {

    // --- [LUMINANCE_METERING_CLIPPING_TEMPERATURE]

    [TestMethod]
    public void LuminanceMeteringClippingComparisonAndTemperatureMatchCpuOracles() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] pixels = [.. Enumerable.Range(0, 64).Select(static i => new Vector4(0.2f + (i % 8 * 0.1f), 0.3f, 0.4f, 1f))];
        PixelPass data = MetalTests.Data(pixels, extent).Opaque;

        float expectedMeanR = pixels.Average(static p => p.X);
        MeasuredValue.Statistic meanColor = Assert.IsInstanceOfType<MeasuredValue.Statistic>(PassEncoder.Measure(data, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb)).Run());
        Assert.AreEqual(expectedMeanR, meanColor.Value.X, 1e-4f);
        Assert.AreEqual(0.3f, meanColor.Value.Y, 1e-4f);
        Assert.AreEqual(0.4f, meanColor.Value.Z, 1e-4f);

        foreach (FrameStatistic stat in FrameStatistic.Items) {
            MeasuredValue.Statistic measured = Assert.IsInstanceOfType<MeasuredValue.Statistic>(PassEncoder.Measure(data, new Measurement.Luminance(stat, Gamut.StandardRgb)).Run());
            Assert.IsTrue(float.IsFinite(measured.Value.X));
        }

        PixelPass gray = MetalTests.Data([.. Enumerable.Repeat(new Vector4(0.36f, 0.36f, 0.36f, 1f), 64)], extent).Opaque;
        MeasuredValue.Stops stops = Assert.IsInstanceOfType<MeasuredValue.Stops>(PassEncoder.Measure(gray, new Measurement.Metering(Metering.Validated(0f, 1f, 0f, Vector2.Zero, Vector2.One).ThrowIfFail(), Gamut.StandardRgb)).Run());
        Assert.AreEqual(-1f, stops.Value, 5e-2f);

        MeasuredValue.Clipped clipped = Assert.IsInstanceOfType<MeasuredValue.Clipped>(PassEncoder.Measure(data, new Measurement.Clipping(new LevelRange(0.25f, 0.75f))).Run());
        Assert.AreEqual(8, clipped.Below[0]);
        Assert.AreEqual(16, clipped.Above[0]);

        Vector4[] shifted = [.. pixels.Select(static p => p with { X = p.X + 0.1f })];
        MeasuredValue.Comparison comparison = Assert.IsInstanceOfType<MeasuredValue.Comparison>(PassEncoder.Measure(MetalTests.Data(shifted, extent).Opaque, new Measurement.Comparison(data)).Run());
        Assert.IsGreaterThan(15d, comparison.Psnr);
        Assert.IsTrue(comparison.Nrmse.IsSome);

        PixelPass white = MetalTests.Data([.. Enumerable.Repeat(Vector4.One, 64)], extent).Opaque;
        MeasuredValue.Cct cct = Assert.IsInstanceOfType<MeasuredValue.Cct>(PassEncoder.Measure(white, new Measurement.Temperature(Gamut.StandardRgb, None)).Run());
        Assert.IsTrue(cct.Value.Cct is >= 6400d and <= 6600d);

        PixelPass transparent = MetalTests.Data([.. Enumerable.Repeat(Vector4.Zero, 64)], extent);
        MetalTests.AssertFailedReason(PassEncoder.Measure(transparent, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb)).RunSafe(), ImagingReason.Empty);
    }

    // --- [SCOPES_PALETTE_LIGHTING_PATCHES]

    [TestMethod]
    public void ScopesPaletteLightingAndChartPatchesExecuteAndMatchGroundTruth() {
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        Vector4[] split = [.. Enumerable.Range(0, 1024).Select(static i => i % 32 < 16 ? new Vector4(0.8f, 0.2f, 0.1f, 1f) : new Vector4(0.1f, 0.2f, 0.9f, 1f))];
        PixelPass data = MetalTests.Data(split, extent).Opaque;
        PixelExtent plot = PixelExtent.Validated(32, 32).ThrowIfFail();

        Scope[] scopes = [
            Scope.Histogram.Validated(4, 2, Gamut.StandardRgb).ThrowIfFail(),
            new Scope.Waveform(plot, Gamut.StandardRgb),
            Scope.Vectorscope.Validated(plot, YbrConfiguration.Rec709, 1f).ThrowIfFail(),
            new Scope.Chromaticity(plot, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear())),
        ];
        foreach (Scope scope in scopes) {
            MeasuredValue.Counts counts = Assert.IsInstanceOfType<MeasuredValue.Counts>(PassEncoder.Measure(data, new Measurement.Scope(scope)).Run());
            Assert.AreEqual(scope.Planes, counts.Planes.Count);
        }

        MeasuredValue.Palette palette = Assert.IsInstanceOfType<MeasuredValue.Palette>(PassEncoder.Measure(data, new Measurement.Palette(2, None, Gamut.StandardRgb)).Run());
        Assert.AreEqual(2, palette.Entries.Count);
        Assert.AreEqual(1f, palette.Entries.Fold(0f, static (sum, entry) => sum + entry.Share), 1e-3f);

        MeasuredValue.Lighting lighting = Assert.IsInstanceOfType<MeasuredValue.Lighting>(PassEncoder.Measure(data, new Measurement.Lighting(Gamut.StandardRgb, extent, 2)).Run());
        Assert.IsTrue(float.IsFinite(lighting.MeanLuminance) && lighting.MeanLuminance > 0f);

        ChartPlacement.Flat placement = ChartPlacement.Flat.Centered(ColorChart.ColorCheckerClassic, new RectangleF(0f, 0f, 32f, 32f), 0.8f, 0.5f).ThrowIfFail();
        MeasuredValue.Patches patches = Assert.IsInstanceOfType<MeasuredValue.Patches>(PassEncoder.Measure(MetalTests.Data([.. Enumerable.Repeat(new Vector4(0.5f, 0.25f, 0.75f, 1f), 1024)], extent).Opaque, new Measurement.Patches(placement, Gamut.StandardRgb)).Run());
        Assert.AreEqual(24, patches.Samples.Patches.Count);
        Assert.AreEqual(0.5f, patches.Samples.Patches[0].X, 1e-3f);
        Assert.AreEqual(0.25f, patches.Samples.Patches[0].Y, 1e-3f);
        Assert.AreEqual(0.75f, patches.Samples.Patches[0].Z, 1e-3f);
    }
}
