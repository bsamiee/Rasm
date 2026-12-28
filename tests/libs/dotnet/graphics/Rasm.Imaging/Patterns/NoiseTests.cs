using CsCheck;
using Rasm.Imaging.Patterns;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Patterns;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NoiseTests {
    [Fact]
    public void SubframeSpinSurvivesBillionsOfForwardOrBackwardTurns()
        => Gen.Int[-1_000_000_000, 1_000_000_000].Select(Gen.Int[0, 255]).Sample(static sample => {
            (int whole, int fraction) = sample;
            VortexField vortex = VortexField.Default with { Spin = 0.25f };

            Assert.Equal(fraction / 256f, vortex.Turns(whole * 4d + fraction / 64d));
        });
}
