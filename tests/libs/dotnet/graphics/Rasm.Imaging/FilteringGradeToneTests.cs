using System.Numerics;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Testing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using UnitsNet;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilteringGradeToneTests {

    // --- [APERTURES]

    private static Fin<Iris> Pupil(int sides, double roundness, double squeeze = 1d)
        => Iris.TryCreate(sides, 0d, roundness, 0d, squeeze, out Iris? iris, out Fault<ImagingReason>? fault) ? iris : fault;

    [Fact]
    public void ABladedIrisWithSharpCornersEnclosesTheAreaOfTheUnitCircle()
        => Gen.Int[3, 64].Sample(static sides => {
            double corner = Pupil(sides, 0d).ThrowIfFail().Circumradius;

            Assert.Equal(double.Pi, sides * corner * corner * double.SinPi(2d / sides) / 2d, 1e-10d);
        });

    [Fact]
    public void ARoundedIrisEnclosesTheAreaOfTheUnitCircle()
        => Gen.Int[3, 64].Select(Gen.Int[1, 9]).Sample(static sample => {
            (int sides, int tenths) = sample;
            double roundness = tenths / 10d;
            double corner = Pupil(sides, roundness).ThrowIfFail().Circumradius;
            double half = double.Pi / sides;
            double bulge = corner / roundness;
            double center = corner * double.Cos(half) - bulge * double.Sqrt(1d - double.Pow(roundness * double.Sin(half), 2d));
            const int Steps = 1 << 12;
            double area = sides * Enumerable.Range(0, Steps).Sum(step => {
                (double sine, double cosine) = double.SinCos(half * ((2d * step + 1d) / Steps - 1d));
                double edge = center * cosine + double.Sqrt(bulge * bulge - double.Pow(center * sine, 2d));
                return edge * edge * half / Steps;
            });

            Assert.Equal(double.Pi, area, 1e-6d);
        });

    [Theory]
    [InlineData(0.5d, 2d)]
    [InlineData(1d, 1d)]
    [InlineData(2d, 1d)]
    public void ASqueezedRoundIrisReachesAsFarAsItsLongerAxis(double squeeze, double reach)
        => Assert.Equal(reach, Pupil(6, 1d, squeeze).ThrowIfFail().Reach, 1e-10d);

    [Fact]
    public void ACompletelyRoundedPupilHasNoBladeCorners()
        => Gen.Int[3, 64].Sample(static sides => Assert.Equal(1d, Pupil(sides, 1d).ThrowIfFail().Circumradius, 1e-10d));

    [Theory]
    [InlineData(2, 0d, 0d, 1d)]
    [InlineData(6, 1.5d, 0d, 1d)]
    [InlineData(6, 0.5d, 1.01d, 1d)]
    [InlineData(6, 0.5d, 0d, 0.49d)]
    [InlineData(6, 0.5d, 0d, 2.01d)]
    public void AnImpossibleApertureIsRefusedBeforeSampling(int blades, double roundness, double obstruction, double squeeze)
        => Expect.FailedReason(Iris.TryCreate(blades, 0d, roundness, obstruction, squeeze, out _, out Fault<ImagingReason>? fault), fault, ImagingReason.Range);

    // --- [FILTERS]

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
    public void AnUnrepresentableBlurCannotAllocateAKernel(double sigma) => Expect.FailedReason(Gaussian.Kernel(sigma), ImagingReason.Range);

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
    public void HalationRequiresAtLeastOneScatteringLayer() => Expect.FailedReason(VideoSignal.Halation(new PixelPass.Frame(), []), ImagingReason.NoSamples);

    // --- [RAMPS]

    [Fact]
    public void TransparentRedAddsNoRedAtTheMidpointOfAnOpaqueBlueFade() {
        ColorRamp ramp = new ColorRamp.Smooth([
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 1d, 0d, 0d, 0d)), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.RgbLinear, 0d, 0d, 1d)), Fraction.MaxValue),
        ]) { Space = ColourSpace.RgbLinear };

        Vector4 midpoint = RampTable.Levels(ramp, Gamut.StandardRgb, 3).ThrowIfFail().Samples[1];

        Expect.Close(new Vector4(0f, 0f, 1f, 0.5f), midpoint, 1e-5d);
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
    public void EndpointSamplingRequiresSpaceForBothStops() => Expect.FailedReason(RampSampling.Endpoint.Positions(1), ImagingReason.Range);

    [Theory]
    [InlineData(false, 0.3f, 0.5f, 0.65f)]
    [InlineData(true, 0.2625f, 0.4625f, 0.70625f)]
    public void ARampEasesWithinTheIntervalBetweenItsStops(bool smoothstep, float red, float green, float blue) {
        ColorRamp.Smooth ramp = Ramp() with { Easing = smoothstep ? Easing.Smoothstep : Easing.Linear };
        Vector4 light = RampTable.Levels(ramp, Gamut.StandardRgb, 9).ThrowIfFail().Samples[3];

        Expect.Close(new Vector4(red, green, blue, 1f), light, 1e-5d);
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

    // --- [GRADES]

    [Fact]
    public void APeriodicHueEditCarriesItsHarmonicSlopeThroughTheRedSeam() {
        ToneCurve shifted = ToneCurve.Validated([
            UnitPoint.Clamped(new(0f, 0.1f)), UnitPoint.Clamped(new(0.25f, 0.3f)), UnitPoint.Clamped(new(0.5f, 0.5f)), UnitPoint.Clamped(new(0.75f, 0.55f)),
        ]).ThrowIfFail();
        GradingHueCurve edited = GradingHueCurve.Neutral(GradingStyle.Linear).Reshaped(HueCurveKind.HueHue, shifted);
        ColorTransform.HueCurve hueTransform = Assert.IsType<ColorTransform.HueCurve>(Assert.Single(edited.Graded(GradingStyle.Linear, Gamut.StandardRgb).ToSeq()));
        CurveKnots knots = hueTransform.Curves[HueCurveKind.HueHue];

        Expect.Close([-0.25f, 0f, 0.25f, 0.5f, 0.75f, 1f], knots.X.AsSpan(), 1e-6f);
        Expect.Close([-0.4f, -0.3f, 0.1f, 0.5f, 0.6f, 0.7f], knots.Y.AsSpan(), 1e-6f);
        Assert.Equal(0.64f, knots.Slopes[1], 1e-5f);
        Assert.Equal(0.64f, knots.Slopes[^1], 1e-5f);
    }

    [Theory]
    [InlineData(99.99d)]
    [InlineData(10_000.01d)]
    public void DisplayPeaksOutsideTheRenderingRangeAreRefused(double nits)
        => Expect.FailedReason(ViewTransform.Aces(DisplayDevice.Srgb with { Peak = Luminance.FromNits(nits) }), ImagingReason.Range);

    [Fact]
    public void AFilmStockWithNoLogLatitudeCannotBeDeveloped() => Expect.FailedReason((FilmStock.Default with { LogRange = new(1f, 1f) }).Developed(), ImagingReason.Degenerate);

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
                static first => {
                    Assert.Equal(0.75f, first.Share, 1e-6f);
                    Assert.True(first.Color.X > first.Color.Z);
                },
                static second => Assert.Equal(0.25f, second.Share, 1e-6f));
        });

    [Fact]
    public void ARepeatedLegendColorStartsANewBandAfterAnInterveningColor() {
        Seq<(Vector4 Color, float Low, float High)> bands = ViewTransform.Bands([Vector4.UnitX, Vector4.UnitX, Vector4.UnitY, Vector4.UnitX], -3f, 3f);

        Assert.Collection(bands,
            static first => Assert.Equal((Vector4.UnitX, -3f, -1f), first),
            static middle => Assert.Equal((Vector4.UnitY, 1f, 1f), middle),
            static last => Assert.Equal((Vector4.UnitX, 3f, 3f), last));
    }

    [Fact]
    public void AHueCenterIsTheSameForAColorAndAnyPositiveScaleOfIt()
        => Assert.Equal(HueRange.Open.Around(new Vector3(1f, -1f, 1f)).ThrowIfFail().Center.X,
            HueRange.Open.Around(new Vector3(float.MaxValue, -float.MaxValue, float.MaxValue)).ThrowIfFail().Center.X);
}
