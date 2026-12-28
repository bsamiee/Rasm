using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Color;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RampTableTests {
    [Fact]
    public void TransparentRedAddsNoRedAtTheMidpointOfAnOpaqueBlueFade() {
        ColorRamp ramp = new ColorRamp.Smooth([
            new RampStop(new Unicolour(ColourSpace.RgbLinear, 1d, 0d, 0d, 0d), Fraction.MinValue),
            new RampStop(new Unicolour(ColourSpace.RgbLinear, 0d, 0d, 1d), Fraction.MaxValue),
        ]) { Space = ColourSpace.RgbLinear };

        Vector4 midpoint = RampTable.Levels(ramp, Gamut.StandardRgb, 3).ThrowIfFail().Samples[1];

        Expect.Close(new Vector4(0f, 0f, 1f, 0.5f), midpoint, 1e-5d);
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
            new RampStop(new Unicolour(ColourSpace.RgbLinear, 0.2d, 0.4d, 0.8d), Fraction.Clamped(0.25f)),
            new RampStop(new Unicolour(ColourSpace.RgbLinear, 0.6d, 0.8d, 0.2d), Fraction.Clamped(0.75f)),
        ]) { Space = ColourSpace.RgbLinear };

    [Fact]
    public void AnIntegralSamplesCellCentersEvenWhenThereIsOnlyOneCell() {
        ColorRamp ramp = new ColorRamp.Smooth([
            new RampStop(new Unicolour(ColourSpace.RgbLinear, 0d), Fraction.MinValue),
            new RampStop(new Unicolour(ColourSpace.RgbLinear, 1d), Fraction.MaxValue),
        ]) { Space = ColourSpace.RgbLinear };

        Assert.Equal(0.5f, Assert.Single(RampTable.Integral(ramp, Gamut.StandardRgb, 1).ThrowIfFail().Samples).X, 1e-5f);
        Expect.Close([0.125f, 0.375f, 0.625f, 0.875f],
            RampTable.Integral(ramp, Gamut.StandardRgb, 4).ThrowIfFail().Samples.Select(static color => color.X).ToArray(), 1e-5f);
    }
}
