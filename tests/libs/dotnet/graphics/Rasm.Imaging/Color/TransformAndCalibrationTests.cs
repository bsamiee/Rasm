using System.Numerics;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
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

    public static TheoryData<ColorTransform> OneWay { get; } = new() {
        Curve(0f, 1f, 0.5f),
        Curve(0f, 0f, 0f),
        new ColorTransform.ToneCurve(new ToneCurveShape.Reinhard(FrameStatistic.White), 0f, Gamut.StandardRgb),
        new ColorTransform.Range((0.5f, 0.25f), (0.5f, 0.75f)),
        new ColorTransform.Range((0.25f, 0.5f), (0.75f, 0.5f)),
    };

    [Theory]
    [MemberData(nameof(OneWay), DisableDiscoveryEnumeration = true)]
    public void AStepThatTurnsBackStaysFlatOrReadsItsWhiteFromThePictureHasNoInverse(ColorTransform step) => Expect.FailedReason(step.Inverse(), ImagingReason.NoInverse);

    private static ColorTransform.ChannelCurve Curve(float first, float middle, float last)
        => new(Lut1D.From(new float[] { first, 0f, 0f, middle, 1f, 1f, last, 2f, 2f }, Vector3.Zero, Vector3.One).ThrowIfFail());

    [Fact]
    public void AnAffineSequenceInvertsTranslationAndScalingInReverseOrder() {
        ColorTransform translation = new ColorTransform.Affine(Matrix4x4.CreateTranslation(0.5f, -0.25f, 1f));
        ColorTransform scale = new ColorTransform.Affine(Matrix4x4.CreateScale(2f, 4f, 0.5f));
        ColorTransform original = ColorTransform.Of([translation, ColorTransform.Of([scale])]);
        ColorTransform inverse = original.Inverse().ThrowIfFail();
        Matrix4x4 applied = inverse.Steps.Fold(Matrix4x4.Identity, static (combined, step) => combined * Assert.IsType<ColorTransform.Affine>(step).Matrix);

        Assert.Equal(new Vector3(0.25f, 0.5f, -0.5f), Vector3.Transform(new Vector3(1.5f, 1f, 0.25f), applied));
    }

    // --- [CALIBRATION]

    public static TheoryData<FrameQuad, bool, Seq<int>> Placements { get; } = new() {
        { Placed(-60f, 540f), false, [0, 6, 12, 18] },
        { Placed(-20f, 580f), false, [] },
        { Placed(600f, 200f), true, [] },
    };

    [Theory]
    [MemberData(nameof(Placements), DisableDiscoveryEnumeration = true)]
    public void AChartReportsThePatchesPastTheFrameEdgeAndAReflection(FrameQuad quad, bool mirrored, Seq<int> outside)
        => Assert.Equal((mirrored, Option<(Angle, Angle)>.None, outside),
            ChartPlacement.Validated(ColorChart.ColorCheckerClassic, quad, 0.5f).ThrowIfFail().Findings(PixelExtent.Reference, Angle.FromDegrees(5d)));

    private static FrameQuad Placed(float left, float right) => FrameQuad.Validated(new(left, 100f), new(right, 100f), new(right, 500f), new(left, 500f)).ThrowIfFail();

    [Fact]
    public void AnObliqueChartReportsTheAngleRatherThanTheChangeInSideLength() {
        FrameQuad oblique = FrameQuad.Validated(new(200f, 100f), new(700f, 100f), new(1000f, 400f), new(200f, 400f)).ThrowIfFail();
        ChartPlacement placement = ChartPlacement.Validated(ColorChart.ColorCheckerClassic, oblique, 0.5f).ThrowIfFail();

        (bool turned, Option<(Angle Smallest, Angle Largest)> skewed, _) = placement.Findings(PixelExtent.Reference, Angle.FromDegrees(5d));
        (Angle smallest, Angle largest) = Assert.Single(skewed.ToSeq());
        Assert.Equal((false, 45d, 135d), (turned, double.Round(smallest.Degrees, 4, MidpointRounding.ToEven), double.Round(largest.Degrees, 4, MidpointRounding.ToEven)));
    }

    [Fact]
    public void AChartFitPredictsAColorThatWasNotUsedToFitIt() {
        Matrix4x4 fitted = s_measured.Fitted(Mixed(s_mix)).ThrowIfFail().Transform.Matrix;

        Expect.Close(new Vector3(0.25f, 1.125f, 1.5f), Vector3.Transform(new Vector3(0.75f, 0.125f, 0.375f), fitted), 1e-5f);
    }

    [Fact]
    public void AChartFitKeepsAUniformGainTooSmallForAFloatDeterminant() {
        Matrix4x4 fitted = s_measured.Fitted(Mixed(Matrix4x4.CreateScale(float.ScaleB(1f, -44)))).ThrowIfFail().Transform.Matrix;

        Expect.Close(new Vector3(0.75f, 0.125f, 0.375f), float.ScaleB(1f, 44) * Vector3.Transform(new Vector3(0.75f, 0.125f, 0.375f), fitted), 1e-5f);
    }

    [Fact]
    public void ChartNormalizationSeparatesOneStopFromTheChannelMix() {
        (SceneExposure exposure, ChannelMixer mixer) = s_measured.Fitted(Mixed(s_mix)).ThrowIfFail().Grade.ThrowIfFail();

        Assert.Equal(1f, exposure.Stops, 1e-5f);
        Expect.Close(new Vector3(0f, 0.5f, 1f), new Vector3(mixer.Red.X, mixer.Green.X, mixer.Blue.X), 1e-5f);
    }

    public static TheoryData<ChartSamples, ChartSamples, ImagingReason> Unsolvable { get; } = new() {
        { Mixed(s_gray), Mixed(s_mix), ImagingReason.Degenerate },
        { s_measured, Mixed(s_gray), ImagingReason.Degenerate },
        { Mixed(Matrix4x4.CreateScale(float.ScaleB(1f, -100))), Mixed(Matrix4x4.CreateScale(float.ScaleB(1f, 100))), ImagingReason.Range },
        { ChartSamples.Reference(ColorChart.ColorCheckerClassic, Gamut.StandardRgb), ChartSamples.Reference(ColorChart.SpyderCheckr24, Gamut.StandardRgb), ImagingReason.Mismatch },
    };

    [Theory]
    [MemberData(nameof(Unsolvable), DisableDiscoveryEnumeration = true)]
    public void AChartFitRefusesPatchesWithoutAVolumeAGainPastAFloatAndAnotherChart(ChartSamples source, ChartSamples target, ImagingReason reason)
        => Expect.FailedReason(source.Fitted(target), reason);

    private static ChartSamples Mixed(Matrix4x4 mix) => ChartSamples.Validated(s_measured.Chart, s_measured.Gamut, s_measured.Patches.Map(patch => Vector3.Transform(patch, mix))).ThrowIfFail();
}
