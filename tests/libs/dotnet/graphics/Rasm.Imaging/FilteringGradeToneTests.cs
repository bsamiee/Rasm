using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Testing;
using Rasm.UI;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using UnitsNet;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FilteringGradeToneTests {

    // --- [FILTERING]

    [Fact]
    public void IrisQuadratureCircumradiusGaussianAndEdgeOperatorsSatisfyAnalyticInvariants() {
        Assert.Equal(2f, Iris.Quadrature.Sum(static node => node.Y), 1e-5f);

        Iris circular = Iris.Create(6, 0d, 1d, 0d, 1d);
        Assert.Equal(1d, circular.Circumradius, 1e-6d);
        Iris hexagon = Iris.Create(6, 0d, 0d, 0d, 1d);
        Assert.Equal(1.09963611d, hexagon.Circumradius, 1e-6d);
        Assert.Equal(2.19927222d, Iris.Create(6, 0d, 0d, 0d, 0.5d).Reach, 1e-6d);
        Assert.False(Iris.TryCreate(2, 0d, 0d, 0d, 1d, out _, out Fault<ImagingReason>? badBlades));
        Assert.Equal(ImagingReason.Range, Assert.IsType<Fault<ImagingReason>>(badBlades).Reason);
        Assert.False(Iris.TryCreate(6, 0d, 1.5d, 0d, 1d, out _, out Fault<ImagingReason>? badRoundness));
        Assert.Equal(ImagingReason.Range, Assert.IsType<Fault<ImagingReason>>(badRoundness).Reason);

        Assert.Equal(1, Gaussian.Taps(0d).ThrowIfFail());
        Assert.Equal(9, Gaussian.Taps(3.2d).ThrowIfFail());
        _ = Expect.FailedReason(Gaussian.Taps(-1d), ImagingReason.Range);

        ImmutableArray<double> l1 = Gaussian.Kernel(2d, norm: 1d).ThrowIfFail();
        Assert.Equal(1d, l1.Sum(), 1e-12d);
        Assert.All(Enumerable.Range(0, l1.Length / 2), i => Assert.Equal(l1[i], l1[^(i + 1)], 1e-12d));
        ImmutableArray<double> l2 = Gaussian.Kernel(2d, norm: 2d).ThrowIfFail();
        Assert.Equal(1d, double.Sqrt(l2.Sum(static w => w * w)), 1e-12d);

        Assert.NotEmpty(EdgeOperator.Items);
        Assert.All(EdgeOperator.Items, static op => {
            Assert.NotEmpty(op.Kernels);
            Assert.True(op.Gain > 0f && float.IsFinite(op.Gain));
        });
    }

    [Fact]
    public void VideoEchoTelevisionFrameRateAndHalationRefusalPreserveContracts() {
        ImmutableArray<double> echo = VideoSignal.Echo(1.5d, 3d, 0.4f).ThrowIfFail();
        Assert.Equal(1d, echo.Sum(), 1e-12d);
        _ = Expect.FailedReason(VideoSignal.Echo(-0.5d, 1d, 0.2f), ImagingReason.Range);

        Assert.Equal(25L, TelevisionSystem.Pal.Frame(1d));
        _ = Expect.FailedReason(VideoSignal.Halation(new PixelPass.Frame(), []), ImagingReason.NoSamples);
    }

    // --- [GRADING]

    [Fact]
    public void GradingPrimaryWheelsHueCurvesHueRangeAndRampTablesWorkAndValidate() {
        Assert.True(GradingPrimary.Neutral(GradingStyle.Linear).Graded(GradingStyle.Linear, Gamut.StandardRgb).IsNone);
        Assert.True((GradingPrimary.Neutral(GradingStyle.Linear) with { Exposure = new(0f, 0f, 0f, 1f) }).Graded(GradingStyle.Linear, Gamut.StandardRgb).IsSome);
        Assert.True(GradingRgbCurve.Neutral(GradingStyle.Linear).Graded(GradingStyle.Linear, 0f).IsNone);

        GradingHueCurve neutralHue = GradingHueCurve.Neutral(GradingStyle.Linear);
        Assert.True(neutralHue.Graded(GradingStyle.Linear, Gamut.StandardRgb).IsNone);
        ToneCurve shifted = ToneCurve.Validated(Knots((0f, 0.1f), (0.25f, 0.3f), (0.5f, 0.5f), (0.75f, 0.8f))).ThrowIfFail();
        GradingHueCurve edited = neutralHue.Reshaped(HueCurveKind.HueHue, shifted);
        ColorTransform.HueCurve hueTransform = Assert.IsType<ColorTransform.HueCurve>(Assert.Single(edited.Graded(GradingStyle.Linear, Gamut.StandardRgb).ToSeq()));
        CurveKnots knots = hueTransform.Curves[HueCurveKind.HueHue];
        Assert.Equal(Some(1f), knots.Period);
        Assert.Equal(knots.Slopes[1], knots.Slopes[^1], 1e-4f);

        _ = Expect.FailedReason(ToneCurve.Validated(Knots((0.5f, 0f), (0.5f, 1f))), UIReason.Order);
        Assert.True(HueRange.Open.Graded(GradingStyle.Linear, Gamut.StandardRgb, 0f, 1f, 0f).IsNone);
        Assert.True(HueRange.Open.Isolated(GradingStyle.Linear, Gamut.StandardRgb).IsNone);
        Assert.True(HueRange.Create(new(0.5f, 0.5f, 0.5f), new(0.2f, 0.2f, 0.2f), new(0.1f, 0.1f, 0.1f)).Isolated(GradingStyle.Linear, Gamut.StandardRgb).IsSome);

        Assert.Equal([0f, 0.5f, 1f], RampSampling.Endpoint.Positions(3).ThrowIfFail());
        Assert.Equal([0.25f, 0.75f], RampSampling.Midpoint.Positions(2).ThrowIfFail());
        _ = Expect.FailedReason(RampSampling.Endpoint.Positions(1), ImagingReason.Range);
        _ = Expect.FailedReason(RampTable.From(RampSampling.Endpoint, []), ImagingReason.NoSamples);
    }

    [Theory]
    [InlineData(false, 0.3d, 0.5d, 0.65d)]
    [InlineData(true, 0.2625d, 0.4625d, 0.70625d)]
    public void RampInterpolatesInLinearLightUsingTheUpperStopsEase(bool eased, double red, double green, double blue) {
        Vector4 light = Light(Ramp() with { Easing = eased ? Easing.Smoothstep : Easing.Linear }, 3);

        Assert.Equal(red, light.X, 6);
        Assert.Equal(green, light.Y, 6);
        Assert.Equal(blue, light.Z, 6);
    }

    [Theory]
    [InlineData(0, 0.2d)]
    [InlineData(2, 0.2d)]
    [InlineData(6, 0.6d)]
    [InlineData(8, 0.6d)]
    public void RampSamplesClampOutsideTheFirstAndLastStop(int sample, double expected) => Assert.Equal(expected, Light(Ramp(), sample).X, 6);

    [Fact]
    public void EmptyRampHasNoColorAndCannotBuildATable() {
        ColorRamp empty = new ColorRamp.Smooth([]);

        Assert.True(empty.At(Fraction.MinValue).IsNone);
        _ = Expect.FailedReason(RampTable.Of(empty, Gamut.StandardRgb, RampSampling.Endpoint), ImagingReason.NoSamples);
    }

    private static ColorRamp.Smooth Ramp()
        => new([
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0.2d, 0.4d, 0.8d)), Fraction.Clamped(0.25f)),
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0.6d, 0.8d, 0.2d)), Fraction.Clamped(0.75f)),
        ]) { Space = ColourSpace.RgbLinear };

    private static Vector4 Light(ColorRamp ramp, int sample) => RampTable.Of(ramp, Gamut.StandardRgb, RampSampling.Endpoint, 9).ThrowIfFail().Samples[sample];

    private static Seq<UnitPoint> Knots(params Seq<(float X, float Y)> points) => points.Map(static point => new UnitPoint(Fraction.Clamped(point.X), Fraction.Clamped(point.Y)));

    // --- [TONE_AND_VIEWS]

    [Fact]
    public void AcesToneCurveShapesFilmStocksPaletteMergeAndLightingReadingWorkAcrossBounds() {
        Assert.True(ViewTransform.Aces(DisplayDevice.Srgb).IsSucc);
        Assert.True(ViewTransform.Aces(DisplayDevice.Rec2100PqHdr).IsSucc);
        _ = Expect.FailedReason(ViewTransform.Aces(DisplayDevice.Srgb with { Peak = Luminance.FromNits(50d) }), ImagingReason.Range);
        _ = Expect.FailedReason(ViewTransform.Aces(DisplayDevice.Srgb with { Peak = Luminance.FromNits(20_000d) }), ImagingReason.Range);

        Assert.True(ToneCurveShape.Fitted(1.5f, 0f, 0.001f, Luminance.FromNits(100d)).IsSucc);
        _ = Expect.FailedReason(ToneCurveShape.Fitted(-1f, 0f, 0.001f, Luminance.FromNits(100d)), ImagingReason.Range);
        Assert.True(ToneCurveShape.Biased(0.85f, new WhiteLevel.Fixed(1f), Luminance.FromNits(100d)).IsSucc);
        _ = Expect.FailedReason(ToneCurveShape.Biased(0f, new WhiteLevel.Fixed(1f), Luminance.FromNits(100d)), ImagingReason.Range);

        Assert.All(Seq(FilmStock.Default, FilmStock.Nostalgia, FilmStock.Silver), static stock => Assert.True(stock.Developed().IsSucc));
        _ = Expect.FailedReason((FilmStock.Default with { LogRange = new(1f, 1f) }).Developed(), ImagingReason.Degenerate);

        Seq<PaletteEntry> merged = PaletteEntry.Merge([
            new(new(0.8f, 0.2f, 0.1f), new(0.2f, 0.2f), 0.4f),
            new(new(0.79f, 0.21f, 0.11f), new(0.3f, 0.3f), 0.2f),
            new(new(0.1f, 0.2f, 0.9f), new(0.8f, 0.8f), 0.4f),
        ], Gamut.StandardRgb);
        Assert.Equal(2, merged.Count);
        Assert.Equal(1f, merged.Sum(static entry => entry.Share), 1e-5f);
        Assert.Equal(0.6f, merged[0].Share, 1e-5f);

        LightingReading highKey = new(new MeasuredValue.Lighting(Vector3.One, Vector3.One, Vector3.One, 1.5f, 2f, 0f, 0.5f, Vector2.UnitX, 0.5f, 0.2f, Backlit: false, merged));
        Assert.Equal(LightingKey.HighKey, highKey.Key);
    }

    [Fact]
    public void ViewTransformLegendAndBandsHandleSingleSampleWithoutDivisionByZeroNaN() {
        PixelExtent single = PixelExtent.Validated(1, 1).ThrowIfFail();
        PixelPass.Point point = Assert.IsType<PixelPass.Point>(ViewTransform.PbrNeutral.Legend(new(Gamut.StandardRgb, new Transfer.Linear()), -2f, 2f, single));
        PixelFrame ramp = Assert.IsType<Pixels.ImageSource.Frame>(Assert.IsType<PixelPass.Image>(point.Input).Source).Data;
        Assert.True(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(ramp.View.Span[0, 0])));

        Seq<(Vector4 Color, float Low, float High)> emptyBands = ViewTransform.Bands([Vector4.One], -2f, 2f);
        Assert.Empty(emptyBands);

        Seq<(Vector4 Color, float Low, float High)> twoBands = ViewTransform.Bands([Vector4.UnitX, Vector4.UnitX, Vector4.UnitY, Vector4.UnitY], 0f, 3f);
        Assert.Equal(2, twoBands.Count);
        Assert.Equal((Vector4.UnitX, 0f, 1f), twoBands[0]);
        Assert.Equal((Vector4.UnitY, 2f, 3f), twoBands[1]);
    }
}
