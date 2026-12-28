using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Color;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BlackbodyTests {
    [Theory]
    [InlineData(0d, 1800d)]
    [InlineData(0.25d, 2188.235294d)]
    [InlineData(0.5d, 2790d)]
    [InlineData(1d, 6200d)]
    public void AGlowPassesThroughTemperaturesEvenlySpacedInMired(double share, double kelvins) {
        RampTable glow = new Blackbody(UnitsNet.Temperature.FromKelvins(1800d), UnitsNet.Temperature.FromKelvins(6200d)).Glow(Gamut.Rec2020).ThrowIfFail();
        Configuration wide = Gamut.Rec2020.Configuration;
        Vector4 light = glow.Samples[(int)(share * (glow.Samples.Length - 1))];

        Expect.Close(new Unicolour(wide, new Wacton.Unicolour.Temperature(kelvins)).Chromaticity,
            new Unicolour(wide, ColourSpace.RgbLinear, light.X, light.Y, light.Z).Chromaticity, 1e-4d,
            static (expected, actual) => double.Hypot(expected.X - actual.X, expected.Y - actual.Y));
    }
}
