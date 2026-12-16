using System.Numerics;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using UnitsNet;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

public sealed class FilteringGradeToneTests {
    [Fact]
    public void TheSqueezedReachCoversTheCornersOfAnEqualAreaPolygon()
        => Gen.Int[3, 64].Select(Gen.Int[50, 100]).Sample(static sample => {
            (int sides, int percent) = sample;
            double squeeze = percent / 100d;
            double radius = Iris.Create(sides, 0d, 0d, 0d, squeeze).Reach * squeeze;
            double apothem = radius * double.CosPi(1d / sides);
            double perimeter = 2d * sides * radius * double.SinPi(1d / sides);

            Assert.Equal(double.Pi, perimeter * apothem / 2d, 1e-10d);
        });

    [Fact]
    public void ACompletelyRoundedPupilHasNoBladeCorners()
        => Gen.Int[3, 64].Sample(static sides => Assert.Equal(1d, Iris.Create(sides, 0d, 1d, 0d, 1d).Circumradius, 1e-10d));

    [Theory]
    [InlineData(2, 0d)]
    [InlineData(6, 1.5d)]
    public void AnImpossibleApertureIsRefusedBeforeSampling(int blades, double roundness) {
        Assert.False(Iris.TryCreate(blades, 0d, roundness, 0d, 1d, out _, out Fault<ImagingReason>? fault));
        Assert.Equal(Some(ImagingReason.Range), Assert.IsType<Fault<ImagingReason>>(fault).Reason);
    }

    [Fact]
    public void GaussianBlurPreservesConstantLightWithoutMovingItsCentroid()
        => Gen.Int[1, 32].Sample(static sigma => {
            ImmutableArray<double> weights = Gaussian.Kernel(sigma).ThrowIfFail();

            Assert.Equal(1d, weights.Sum(), 1e-12d);
            Assert.Equal(0d, weights.Select((weight, i) => weight * (i - (weights.Length - 1) / 2d)).Sum(), 1e-12d);
            Assert.Equal(double.Exp(-0.5d), weights[weights.Length / 2 + sigma] / weights[weights.Length / 2], 1e-10d);
        });

    [Fact]
    public void FilteringIndependentNoisePreservesItsVariance()
        => Gen.Int[1, 128].Sample(static quarters => {
            ImmutableArray<double> weights = Gaussian.Kernel(quarters / 4d, norm: 2d).ThrowIfFail();

            Assert.Equal(1d, weights.Sum(static weight => weight * weight), 1e-12d);
        });

    [Fact]
    public void ZeroBlurLeavesOnlyTheOriginalSample() => Assert.Equal([1d], Gaussian.Kernel(0d).ThrowIfFail());

    [Theory]
    [InlineData(-0.5d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.MaxValue)]
    public void AnUnrepresentableBlurCannotAllocateAKernel(double sigma)
        => Expect.FailedReason(Gaussian.Kernel(sigma), ImagingReason.Range);

    [Fact]
    public void ASharpVideoEchoDelaysItsShareOfLightByTheRequestedFractionOfAPixel()
        => Gen.Int[-40, 40].Select(Gen.Int[1, 16]).Sample(static sample => {
            (int quarters, int parts) = sample;
            double delay = quarters / 4d;
            float share = parts / 16f;
            ImmutableArray<double> echo = VideoSignal.Echo(0d, delay, share).ThrowIfFail();

            Assert.Equal(1d, echo.Sum(), 1e-12d);
            Assert.Equal(delay * share, echo.Select((weight, i) => weight * (echo.Length / 2 - i)).Sum(), 1e-12d);
        });

    [Fact]
    public void HalationRequiresAtLeastOneScatteringLayer()
        => Expect.FailedReason(VideoSignal.Halation(new PixelPass.Frame(), []), ImagingReason.NoSamples);

    [Fact]
    public void APeriodicHueEditMeetsTheRedSeamWithTheSameSlopeFromBothSides() {
        GradingHueCurve neutralHue = GradingHueCurve.Neutral(GradingStyle.Linear);
        ToneCurve shifted = ToneCurve.Validated(Knots((0f, 0.1f), (0.25f, 0.3f), (0.5f, 0.5f), (0.75f, 0.8f))).ThrowIfFail();
        GradingHueCurve edited = neutralHue.Reshaped(HueCurveKind.HueHue, shifted);
        ColorTransform.HueCurve hueTransform = Assert.IsType<ColorTransform.HueCurve>(Assert.Single(edited.Graded(GradingStyle.Linear, Gamut.StandardRgb).ToSeq()));
        CurveKnots knots = hueTransform.Curves[HueCurveKind.HueHue];
        Assert.Equal(Some(1f), knots.Period);
        Assert.Equal(1f, knots.Y[^1] - knots.Y[1], 1e-5f);
        Assert.Equal(knots.Slopes[1], knots.Slopes[^1], 1e-4f);
    }

    [Fact]
    public void AnIntegralSamplesCellCentersEvenWhenThereIsOnlyOneCell() {
        ColorRamp ramp = new ColorRamp.Smooth([
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0d)), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 1d)), Fraction.MaxValue),
        ]) { Space = ColourSpace.RgbLinear };

        Assert.Equal(0.5f, Assert.Single(RampTable.Integral(ramp, Gamut.StandardRgb, 1).ThrowIfFail().Samples).X, 1e-5f);
        Expect.Close([0.125f, 0.375f, 0.625f, 0.875f],
            RampTable.Integral(ramp, Gamut.StandardRgb, 4).ThrowIfFail().Samples.Select(static color => color.X).ToArray(), 1e-5f);
    }

    [Fact]
    public void TransparentRedAddsNoRedAtTheMidpointOfAnOpaqueBlueFade() {
        ColorRamp ramp = new ColorRamp.Smooth([
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 1d, 0d, 0d, 0d)), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0d, 0d, 1d)), Fraction.MaxValue),
        ]) { Space = ColourSpace.RgbLinear };

        Vector4 midpoint = RampTable.Levels(ramp, Gamut.StandardRgb, 3).ThrowIfFail().Samples[1];

        Expect.Close(new Vector4(0f, 0f, 1f, 0.5f), midpoint, 1e-5d, static (a, b) => Vector4.Distance(a, b));
    }

    [Fact]
    public void AThemeDependentStopCannotBeBakedIntoAnImage() {
        ColorRamp ramp = new ColorRamp.Stepped([
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0d)), Fraction.MinValue),
            new Stop(new ColorValue.Ground(), Fraction.Half),
        ]);

        Expect.FailedReason(RampTable.Levels(ramp, Gamut.StandardRgb, 3), ImagingReason.Unsupported);
    }

    [Fact]
    public void EndpointSamplingRequiresSpaceForBothStops()
        => Expect.FailedReason(RampSampling.Endpoint.Positions(1), ImagingReason.Range);

    public static TheoryData<Easing, Vector4> EasedColors => new() {
        { Easing.Linear, new Vector4(0.3f, 0.5f, 0.65f, 1f) },
        { Easing.Smoothstep, new Vector4(0.2625f, 0.4625f, 0.70625f, 1f) },
    };

    [Theory]
    [MemberData(nameof(EasedColors))]
    public void ARampEasesWithinTheIntervalBetweenItsStops(Easing easing, Vector4 expected) {
        Vector4 light = RampTable.Levels(Ramp() with { Easing = easing }, Gamut.StandardRgb, 9).ThrowIfFail().Samples[3];

        Expect.Close(expected, light, 1e-5d, static (a, b) => Vector4.Distance(a, b));
    }

    [Theory]
    [InlineData(0, 0.2d)]
    [InlineData(2, 0.2d)]
    [InlineData(6, 0.6d)]
    [InlineData(8, 0.6d)]
    public void RampSamplesClampOutsideTheFirstAndLastStop(int sample, double expected) => Assert.Equal(expected, RampTable.Levels(Ramp(), Gamut.StandardRgb, 9).ThrowIfFail().Samples[sample].X, 6);

    [Fact]
    public void EmptyRampHasNoColorAndCannotBuildATable() {
        ColorRamp empty = new ColorRamp.Smooth([]);

        _ = Expect.FailedReason(RampTable.Of(empty, Gamut.StandardRgb, RampSampling.Endpoint), ImagingReason.NoSamples);
    }

    private static ColorRamp.Smooth Ramp()
        => new([
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0.2d, 0.4d, 0.8d)), Fraction.Clamped(0.25f)),
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0.6d, 0.8d, 0.2d)), Fraction.Clamped(0.75f)),
        ]) { Space = ColourSpace.RgbLinear };

    private static Seq<UnitPoint> Knots(params Seq<(float X, float Y)> points) => points.Map(static point => new UnitPoint(Fraction.Clamped(point.X), Fraction.Clamped(point.Y)));

    [Theory]
    [InlineData(50d)]
    [InlineData(20_000d)]
    public void DisplayPeaksOutsideTheRenderingRangeAreRefused(double nits)
        => Expect.FailedReason(ViewTransform.Aces(DisplayDevice.Srgb with { Peak = Luminance.FromNits(nits) }), ImagingReason.Range);

    [Fact]
    public void AFilmStockWithNoLogLatitudeCannotBeDeveloped()
        => Expect.FailedReason((FilmStock.Default with { LogRange = new(1f, 1f) }).Developed(), ImagingReason.Degenerate);

    [Fact]
    public void SplittingALightIntoExposuresPreservesItsTotalShareAndRank()
        => Gen.Int[-6, 6].Select(Gen.Int[1, 7]).Sample(static sample => {
            (int stops, int eighths) = sample;
            Vector3 warm = new(0.8f, 0.2f, 0.1f);
            Vector3 cool = new(0.1f, 0.2f, 0.9f);
            float split = 0.75f * eighths / 8f;
            Seq<PaletteEntry> merged = PaletteEntry.Merge([
                new(warm, Vector2.Zero, split),
                new(cool, Vector2.One, 0.25f),
                new(warm * float.Exp2(stops), Vector2.UnitX, 0.75f - split),
            ], Gamut.StandardRgb);

            Assert.Collection(merged,
                first => {
                    Assert.Equal(0.75f, first.Share, 1e-6f);
                    Assert.True(first.Color.X > first.Color.Z);
                },
                second => Assert.Equal(0.25f, second.Share, 1e-6f));
        });

    [Fact]
    public void ARepeatedLegendColorStartsANewBandAfterAnInterveningColor() {
        Seq<(Vector4 Color, float Low, float High)> bands = ViewTransform.Bands([Vector4.UnitX, Vector4.UnitX, Vector4.UnitY, Vector4.UnitX], -3f, 3f);

        Assert.Collection(bands,
            first => Assert.Equal((Vector4.UnitX, -3f, -1f), first),
            middle => Assert.Equal((Vector4.UnitY, 1f, 1f), middle),
            last => Assert.Equal((Vector4.UnitX, 3f, 3f), last));
    }
}
