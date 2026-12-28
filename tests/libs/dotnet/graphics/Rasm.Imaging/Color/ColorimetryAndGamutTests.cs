using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Color;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ColorimetryAndGamutTests {

    // --- [COLORIMETRY]

    [Fact]
    public void StandardObserverMatchesThePublishedFiveHundredFiftyFiveNanometerRow() {
        Arr<(float Wavelength, Vector3 Matching)> rows = StandardObserver.Matching(Gamut.StandardRgb).ThrowIfFail();
        (_, Vector3 working) = Assert.Single(rows, static row => row.Wavelength is 555f);
        Matrix4x4 rgbToXyz = new(
            0.4123908f, 0.2126390f, 0.0193308f, 0f,
            0.3575843f, 0.7151687f, 0.1191948f, 0f,
            0.1804808f, 0.0721923f, 0.9505322f, 0f,
            0f, 0f, 0f, 1f);

        Expect.Close(new Vector3(0.5120501f, 1f, 0.00575f), Vector3.Transform(working, rgbToXyz), 5e-5f);
    }

    [Fact]
    public void AnObserverWithoutMatchingValuesHasNoLocus() => Expect.FailedReason(new Observer([], nameof(AnObserverWithoutMatchingValuesHasNoLocus)).Locus, ImagingReason.Missing);

    [Fact]
    public void ACustomObserverTracesTheChromaticityOfEachMonochromaticLight() {
        Observer ramp = new([with(Cmf.RequiredWavelengths.ToDictionary(static wavelength => wavelength, static wavelength => (wavelength - 300d, 100d, 900d - wavelength)))],
            nameof(ACustomObserverTracesTheChromaticityOfEachMonochromaticLight));
        Arr<Vector2> locus = ramp.Locus.ThrowIfFail();

        Assert.NotEmpty(locus);
        Assert.All(locus.Index(), static point => Expect.Close(new Vector2((60 + point.Index) / 700f, 1f / 7f), point.Item, 1e-6));
    }

    [Fact]
    public void AdaptingTheD50WhiteProducesTheD65White() {
        Matrix4x4 adaptation = Gamut.StandardRgb.Adapting(XyzConfiguration.D50.WhitePoint);
        Vector3 d50 = new(0.3457f / 0.3585f, 1f, 0.2958f / 0.3585f);
        Vector3 d65 = new(0.3127f / 0.3290f, 1f, 0.3583f / 0.3290f);

        Vector3 adapted = Vector3.Transform(Vector3.Transform(d50, Gamut.StandardRgb.FromXyz), adaptation);
        Expect.Close(d65, Vector3.Transform(adapted, Gamut.StandardRgb.ToXyz), 5e-4f);
    }

    [Theory]
    [InlineData(0f)]
    [InlineData(-1f)]
    public void LightWithoutPositiveLuminanceHasNoCorrelatedColorTemperature(float level) => Expect.FailedReason(Gamut.StandardRgb.Temperature(new Vector3(level)), ImagingReason.Range);

    // --- [GAMUTS]

    [Fact]
    public void ACustomGamutConvertsEachPurePrimaryToItsStatedChromaticity() {
        Gamut gamut = Gamut.Parse("primaries:0.65:0.32:0.28:0.62:0.14:0.05:0.3127:0.3290", CultureInfo.InvariantCulture);
        Vector3 red = Vector3.Transform(Vector3.UnitX, gamut.ToXyz);
        Vector3 green = Vector3.Transform(Vector3.UnitY, gamut.ToXyz);
        Vector3 blue = Vector3.Transform(Vector3.UnitZ, gamut.ToXyz);

        Assert.Equal(0.65f, red.X / (red.X + red.Y + red.Z), 1e-5f);
        Assert.Equal(0.62f, green.Y / (green.X + green.Y + green.Z), 1e-5f);
        Assert.Equal(0.81f, blue.Z / (blue.X + blue.Y + blue.Z), 1e-5f);
    }

    [Theory]
    [InlineData(0.6808d, 0.68f)]
    [InlineData(0.6812d, 0.6812f)]
    public void StatedPrimariesTakeARecognizedGamutOnlyWithinItsMatchingTolerance(double redX, float expectedRedX) {
        Gamut gamut = Gamut.Of(new(redX, 0.32d), new(0.265d, 0.69d), new(0.15d, 0.06d), XyzConfiguration.D65.WhitePoint).ThrowIfFail();
        Vector3 red = Vector3.Transform(Vector3.UnitX, gamut.ToXyz);

        Assert.Equal(expectedRedX, red.X / (red.X + red.Y + red.Z), 1e-5f);
    }

    [Theory]
    [InlineData(0.64d, 0.33d, 0.64d, 0.33d, 0.15d, 0.06d)]
    [InlineData(0.30d, 0.30d, 0.40d, 0.40d, 0.50d, 0.50d)]
    public void PrimaryTriplesWithoutAColorVolumeAreRefused(double rx, double ry, double gx, double gy, double bx, double by)
        => Expect.FailedReason(Gamut.Of(new(rx, ry), new(gx, gy), new(bx, by), XyzConfiguration.D65.WhitePoint), ImagingReason.Degenerate);

    [Theory]
    [InlineData(-0.01f, 1.2f, 1.2f)]
    [InlineData(1f, 1.2f, 1.2f)]
    [InlineData(0.8f, 1f, 1.2f)]
    [InlineData(0.8f, float.PositiveInfinity, 1.2f)]
    [InlineData(0.8f, 1.2f, 0f)]
    [InlineData(0.8f, 1.2f, float.PositiveInfinity)]
    public void GamutCompressionRefusesASingularKneeOrUnboundedPower(float threshold, float limit, float power)
        => Expect.FailedReason(GamutCompression.TryCreate(new(0.8f, threshold, 0.85f), new(1.15f, 1.25f, limit), power, out _, out Fault<ImagingReason>? fault),
            fault, ImagingReason.Range);
}
