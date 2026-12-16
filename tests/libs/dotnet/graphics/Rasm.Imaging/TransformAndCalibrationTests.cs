using System.Numerics;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests;

public sealed class TransformAndCalibrationTests {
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

    [Fact]
    public void AChartReportsOnlyThePatchesThatCrossTheFrameEdge() {
        PixelExtent frame = PixelExtent.Validated(1920, 1080).ThrowIfFail();
        FrameQuad quad = FrameQuad.Validated(new(-100f, 100f), new(500f, 100f), new(500f, 500f), new(-100f, 500f)).ThrowIfFail();
        ChartPlacement.Flat placement = ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, quad, 0.5f).ThrowIfFail();

        ChartFinding.PatchesOutside outside = Assert.IsType<ChartFinding.PatchesOutside>(Assert.Single(placement.Findings(frame, Angle.FromDegrees(5d))));
        Assert.Equal([0, 6, 12, 18], outside.Patches);
    }

    [Fact]
    public void AHorizontalReflectionIsReportedEvenWhenAllPatchesFit() {
        PixelExtent frame = PixelExtent.Validated(1920, 1080).ThrowIfFail();
        FrameQuad mirrored = FrameQuad.Validated(new(600f, 100f), new(200f, 100f), new(200f, 400f), new(600f, 400f)).ThrowIfFail();
        ChartPlacement.Flat placement = ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, mirrored, 0.5f).ThrowIfFail();

        Assert.IsType<ChartFinding.Reversed>(Assert.Single(placement.Findings(frame, Angle.FromDegrees(5d))));
    }

    [Fact]
    public void AnObliqueChartReportsTheAngleRatherThanTheChangeInSideLength() {
        PixelExtent frame = PixelExtent.Validated(1920, 1080).ThrowIfFail();
        FrameQuad oblique = FrameQuad.Validated(new(200f, 100f), new(700f, 100f), new(1000f, 400f), new(200f, 400f)).ThrowIfFail();
        ChartPlacement.Flat placement = ChartPlacement.Flat.Validated(ColorChart.ColorCheckerClassic, oblique, 0.5f).ThrowIfFail();

        ChartFinding.Distorted finding = Assert.IsType<ChartFinding.Distorted>(Assert.Single(placement.Findings(frame, Angle.FromDegrees(5d))));
        Assert.Equal(45d, finding.Smallest.Degrees, 1e-4d);
        Assert.Equal(135d, finding.Largest.Degrees, 1e-4d);
    }

    [Fact]
    public void AChartFitPredictsAColorThatWasNotUsedToFitIt() {
        (ChartSamples source, ChartSamples target) = SampleChart();
        ChartFit fit = ChartFit.Solve(source, target).ThrowIfFail();

        Expect.Close(new Vector3(0.25f, 1.125f, 1.5f), Vector3.Transform(new Vector3(0.75f, 0.125f, 0.375f), fit.Transform.Matrix),
            1e-5f, static (left, right) => Vector3.Distance(left, right));
    }

    [Fact]
    public void ChartNormalizationSeparatesOneStopFromTheChannelMix() {
        (ChartSamples source, ChartSamples target) = SampleChart();
        ChartTransform normalized = ChartFit.Solve(source, target).ThrowIfFail().Normalized.ThrowIfFail();

        Assert.Equal(1f, normalized.Stops, 1e-5f);
        Expect.Close(new Vector3(0f, 0.5f, 1f), Vector3.Transform(Vector3.UnitX, normalized.Matrix), 1e-5f,
            static (left, right) => Vector3.Distance(left, right));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void AChartFitRefusesRankDeficiencyInEitherSetOfMeasurements(bool sourceIsDegenerate) {
        (ChartSamples source, ChartSamples target) = SampleChart();
        ChartSamples degenerate = ChartSamples.Validated(source.Chart, source.Gamut,
            [new(0.25f), new(0.5f), new(0.625f), new(0.125f)]).ThrowIfFail();

        _ = Expect.FailedReason(sourceIsDegenerate ? ChartFit.Solve(degenerate, target) : ChartFit.Solve(source, degenerate), ImagingReason.Degenerate);
    }

    [Fact]
    public void AChartFitRefusesMeasurementsAgainstADifferentReference() {
        (ChartSamples source, _) = SampleChart();
        ChartSamples other = ChartSamples.Reference(ColorChart.SpyderCheckr24, Gamut.StandardRgb);

        _ = Expect.FailedReason(ChartFit.Solve(source, other), ImagingReason.Mismatch);
    }

    private static (ChartSamples Source, ChartSamples Target) SampleChart() {
        ColorChart chart = ColorChart.Validated(2, 3, [Vector3.UnitX, Vector3.UnitY, Vector3.UnitZ, Vector3.One]).ThrowIfFail();
        Gamut gamut = Gamut.StandardRgb;
        return (ChartSamples.Validated(chart, gamut, [new(0.25f, 0.125f, 0.0625f), new(0.125f, 0.5f, 0.25f), new(0.5f, 0.25f, 1f), new(0.125f)]).ThrowIfFail(),
            ChartSamples.Validated(chart, gamut, [new(0.25f, 0.3125f, 0.5f), new(1f, 0.375f, 0.25f), new(0.5f, 1.5f, 1f), new(0.25f)]).ThrowIfFail());
    }
}
