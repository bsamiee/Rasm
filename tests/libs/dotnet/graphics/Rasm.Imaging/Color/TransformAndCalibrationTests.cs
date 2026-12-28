using System.Numerics;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests.Color;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TransformAndCalibrationTests {
    private static readonly ChartSamples s_measured = ChartSamples.Validated(
        ColorChart.Validated(2, 3, [Vector3.UnitX, Vector3.UnitY, Vector3.UnitZ, Vector3.One]).ThrowIfFail(), Gamut.StandardRgb,
        [new(0.25f, 0.125f, 0.0625f), new(0.125f, 0.5f, 0.25f), new(0.5f, 0.25f, 1f), new(0.125f)]).ThrowIfFail();

    private static readonly Matrix4x4 s_mix = new(
        0f, 1f, 2f, 0f,
        2f, 0f, 0f, 0f,
        0f, 1f, 0f, 0f,
        0f, 0f, 0f, 1f);

    private static readonly Matrix4x4 s_gray = new(
        1f, 1f, 1f, 0f,
        1f, 1f, 1f, 0f,
        1f, 1f, 1f, 0f,
        0f, 0f, 0f, 1f);

    // --- [TRANSFORMS]

    [Fact]
    public void HalfDomainInverseRecoversSignedSignalsOnBothRisingAndFallingChannels() {
        float[] entries = [
            .. Enumerable.Range(0, ushort.MaxValue + 1)
                .Select(static code => (float)BitConverter.UInt16BitsToHalf((ushort)code))
                .SelectMany(static signal => float.IsFinite(signal) ? new[] { 2f * signal, -4f * signal, 8f * signal } : [0f, 0f, 0f]),
        ];
        Lut1D forward = Lut1D.From(entries, Vector3.Zero, Vector3.One, halfDomain: true).ThrowIfFail();
        ColorTransform inverted = new ColorTransform.ChannelCurve(forward).Inverse().ThrowIfFail();
        Lut1D inverse = Assert.IsType<ColorTransform.ChannelCurve>(inverted).Table;

        Gen.Int[-4096, 4096].Sample(code => {
            float signal = (float)(Half)(code / 8f);
            int row = 3 * BitConverter.HalfToUInt16Bits((Half)signal);
            Expect.Close([signal / 2f, -signal / 4f, signal / 8f], inverse.Data.Slice(row, 3), 1e-6f);
        });
    }

    [Theory]
    [InlineData(1f, 0.5f)]
    [InlineData(0f, 0f)]
    public void AChannelThatReversesDirectionOrStaysFlatHasNoUniqueInverse(float middle, float last) {
        Lut1D table = Lut1D.From(new float[] { 0f, 0f, 0f, 1f, middle, 1f, 2f, last, 2f }, Vector3.Zero, Vector3.One).ThrowIfFail();

        _ = Expect.FailedReason(new ColorTransform.ChannelCurve(table).Inverse(), ImagingReason.NoInverse);
    }

    [Fact]
    public void ACurveThatReadsItsWhiteFromThePictureItCompressesHasNoInverse()
        => Expect.FailedReason(new ColorTransform.ToneCurve(new ToneCurveShape.ReinhardExtended(FrameStatistic.White), 0f, Gamut.StandardRgb).Inverse(), ImagingReason.NoInverse);

    [Fact]
    public void AnAffineSequenceInvertsTranslationAndScalingInReverseOrder() {
        ColorTransform translation = new ColorTransform.Affine(Matrix4x4.CreateTranslation(0.5f, -0.25f, 1f));
        ColorTransform scale = new ColorTransform.Affine(Matrix4x4.CreateScale(2f, 4f, 0.5f));
        ColorTransform original = ColorTransform.Of([translation, ColorTransform.Of([scale])]);
        ColorTransform inverse = original.Inverse().ThrowIfFail();
        Matrix4x4 applied = inverse.Steps.Fold(Matrix4x4.Identity, static (combined, step) => combined * Assert.IsType<ColorTransform.Affine>(step).Matrix);

        Assert.Equal(new Vector3(0.25f, 0.5f, -0.5f), Vector3.Transform(new Vector3(1.5f, 1f, 0.25f), applied));
    }

    [Theory]
    [InlineData(0.5f, 0.25f, 0.5f, 0.75f)]
    [InlineData(0.25f, 0.5f, 0.75f, 0.5f)]
    public void ARangeWithEqualEndpointsHasNoInverse(float lowIn, float lowOut, float highIn, float highOut)
        => Expect.FailedReason(new ColorTransform.Range((lowIn, lowOut), (highIn, highOut)).Inverse(), ImagingReason.NoInverse);

    // --- [CALIBRATION]

    public static TheoryData<float, Seq<ChartFinding>> FrameEdges { get; } = new() {
        { -60f, [new ChartFinding.PatchesOutside([0, 6, 12, 18])] },
        { -20f, [] },
    };

    [Theory]
    [MemberData(nameof(FrameEdges), DisableDiscoveryEnumeration = true)]
    public void AChartReportsOnlyThePatchesThatCrossTheFrameEdge(float left, Seq<ChartFinding> expected) {
        FrameQuad quad = FrameQuad.Validated(new(left, 100f), new(left + 600f, 100f), new(left + 600f, 500f), new(left, 500f)).ThrowIfFail();
        ChartPlacement.Flat placement = ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, quad, 0.5f).ThrowIfFail();

        Assert.Equal(expected, placement.Findings(PixelExtent.Reference, Angle.FromDegrees(5d)));
    }

    [Fact]
    public void AHorizontalReflectionIsReportedEvenWhenAllPatchesFit() {
        FrameQuad mirrored = FrameQuad.Validated(new(600f, 100f), new(200f, 100f), new(200f, 400f), new(600f, 400f)).ThrowIfFail();
        ChartPlacement.Flat placement = ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, mirrored, 0.5f).ThrowIfFail();

        Assert.IsType<ChartFinding.Reversed>(Assert.Single(placement.Findings(PixelExtent.Reference, Angle.FromDegrees(5d))));
    }

    [Fact]
    public void AnObliqueChartReportsTheAngleRatherThanTheChangeInSideLength() {
        FrameQuad oblique = FrameQuad.Validated(new(200f, 100f), new(700f, 100f), new(1000f, 400f), new(200f, 400f)).ThrowIfFail();
        ChartPlacement.Flat placement = ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, oblique, 0.5f).ThrowIfFail();

        ChartFinding.Distorted finding = Assert.IsType<ChartFinding.Distorted>(Assert.Single(placement.Findings(PixelExtent.Reference, Angle.FromDegrees(5d))));
        Assert.Equal(45d, finding.Smallest.Degrees, 1e-4d);
        Assert.Equal(135d, finding.Largest.Degrees, 1e-4d);
    }

    [Fact]
    public void AChartFitPredictsAColorThatWasNotUsedToFitIt() {
        ChartFit fit = ChartFit.Solve(s_measured, Mixed(s_mix)).ThrowIfFail();

        Expect.Close(new Vector3(0.25f, 1.125f, 1.5f), Vector3.Transform(new Vector3(0.75f, 0.125f, 0.375f), fit.Transform.Matrix), 1e-5f);
    }

    [Fact]
    public void AChartFitKeepsAUniformGainTooSmallForAFloatDeterminant() {
        ChartFit fit = ChartFit.Solve(s_measured, Mixed(Matrix4x4.CreateScale(float.ScaleB(1f, -44)))).ThrowIfFail();

        Expect.Close(new Vector3(0.75f, 0.125f, 0.375f), float.ScaleB(1f, 44) * Vector3.Transform(new Vector3(0.75f, 0.125f, 0.375f), fit.Transform.Matrix), 1e-5f);
    }

    [Fact]
    public void AChartFitRefusesAGainBeyondTheFloatRange()
        => Expect.FailedReason(ChartFit.Solve(Mixed(Matrix4x4.CreateScale(float.ScaleB(1f, -100))), Mixed(Matrix4x4.CreateScale(float.ScaleB(1f, 100)))), ImagingReason.Range);

    [Fact]
    public void ChartNormalizationSeparatesOneStopFromTheChannelMix() {
        ChartTransform normalized = ChartFit.Solve(s_measured, Mixed(s_mix)).ThrowIfFail().Normalized.ThrowIfFail();

        Assert.Equal(1f, normalized.Stops, 1e-5f);
        Expect.Close(new Vector3(0f, 0.5f, 1f), Vector3.Transform(Vector3.UnitX, normalized.Matrix), 1e-5f);
    }

    [Fact]
    public void AChartFitRefusesSourceMeasurementsThatSpanNoColorVolume() => Expect.FailedReason(ChartFit.Solve(Mixed(s_gray), Mixed(s_mix)), ImagingReason.Degenerate);

    [Fact]
    public void AChartFitRefusesTargetMeasurementsThatSpanNoColorVolume() => Expect.FailedReason(ChartFit.Solve(s_measured, Mixed(s_gray)), ImagingReason.Degenerate);

    [Fact]
    public void AChartFitRefusesMeasurementsAgainstADifferentReference()
        => Expect.FailedReason(
            ChartFit.Solve(ChartSamples.Reference(ColorChart.ColorCheckerClassic, Gamut.StandardRgb), ChartSamples.Reference(ColorChart.SpyderCheckr24, Gamut.StandardRgb)),
            ImagingReason.Mismatch);

    private static ChartSamples Mixed(Matrix4x4 mix) => ChartSamples.Validated(s_measured.Chart, s_measured.Gamut, s_measured.Patches.Map(patch => Vector3.Transform(patch, mix))).ThrowIfFail();
}
