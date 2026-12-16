using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

public sealed class ColorimetryAndGamutTests {
    [Fact]
    public void StandardObserverMatchesThePublishedFiveHundredFiftyFiveNanometerRow() {
        Arr<(float Wavelength, Vector3 Matching)> rows = StandardObserver.Matching(Gamut.StandardRgb).ThrowIfFail();
        (_, Vector3 working) = Assert.Single(rows, static row => row.Wavelength == 555f);
        Matrix4x4 rgbToXyz = new(
            0.4123908f, 0.2126390f, 0.0193308f, 0f,
            0.3575843f, 0.7151687f, 0.1191948f, 0f,
            0.1804808f, 0.0721923f, 0.9505322f, 0f,
            0f, 0f, 0f, 1f);

        Expect.Close(new Vector3(0.5120501f, 1f, 0.00575f), Vector3.Transform(working, rgbToXyz), 5e-5f,
            static (left, right) => Vector3.Distance(left, right));
    }

    [Fact]
    public void AnObserverWithoutASpectrumRefusesToProvideALocus()
        => Expect.FailedReason(new Observer(new Cmf(), nameof(AnObserverWithoutASpectrumRefusesToProvideALocus)).Locus, ImagingReason.Missing);

    [Fact]
    public void AdaptingTheD50WhiteProducesTheD65White() {
        Matrix4x4 adaptation = Gamut.StandardRgb.Adapting(XyzConfiguration.D50.WhitePoint);
        Vector3 d50 = new(0.3457f / 0.3585f, 1f, 0.2958f / 0.3585f);
        Vector3 d65 = new(0.3127f / 0.3290f, 1f, 0.3583f / 0.3290f);

        Vector3 adapted = Vector3.Transform(Vector3.Transform(d50, Gamut.StandardRgb.FromXyz), adaptation);
        Expect.Close(d65, Vector3.Transform(adapted, Gamut.StandardRgb.ToXyz), 5e-4f, static (left, right) => Vector3.Distance(left, right));
    }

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

    [Fact]
    public void NearbyPrimariesUseTheRecognizedGamut() {
        Gamut gamut = Gamut.Of(new(0.64001d, 0.33d), new(0.30d, 0.60d), new(0.15d, 0.06d), XyzConfiguration.D65.WhitePoint).ThrowIfFail();

        Assert.Equal(Gamut.StandardRgb, gamut);
    }

    [Theory]
    [InlineData(0.64d, 0.33d, 0.64d, 0.33d, 0.15d, 0.06d)]
    [InlineData(0.30d, 0.30d, 0.40d, 0.40d, 0.50d, 0.50d)]
    public void PrimaryTriplesWithoutAColorVolumeAreRefused(double rx, double ry, double gx, double gy, double bx, double by)
        => Expect.FailedReason(Gamut.Of(new(rx, ry), new(gx, gy), new(bx, by), XyzConfiguration.D65.WhitePoint), ImagingReason.Degenerate);

    [Fact]
    public void BlackHasNoCorrelatedColorTemperature()
        => Expect.FailedReason(Gamut.StandardRgb.Temperature(Vector3.Zero), ImagingReason.Range);

    [Theory]
    [InlineData(-0.01f, 1.2f, 1.2f)]
    [InlineData(1f, 1.2f, 1.2f)]
    [InlineData(0.8f, 1f, 1.2f)]
    [InlineData(0.8f, float.PositiveInfinity, 1.2f)]
    [InlineData(0.8f, 1.2f, 0f)]
    [InlineData(0.8f, 1.2f, float.PositiveInfinity)]
    public void GamutCompressionRefusesASingularKneeOrUnboundedPower(float threshold, float limit, float power) {
        Assert.False(GamutCompression.TryCreate(new(0.8f, threshold, 0.85f), new(1.15f, 1.25f, limit), power, out _, out Fault<ImagingReason>? fault));
        Assert.Equal(Some(ImagingReason.Range), Assert.IsType<Fault<ImagingReason>>(fault).Reason);
    }
}
