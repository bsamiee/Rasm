using Rasm.Editing.Values;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ColorRampTests {
    private sealed class RedToBlue : Colourmap {
        public override Unicolour Map(double x) => Css.Red.Mix(Css.Blue, ColourSpace.Rgb, x);
    }

    public static TheoryData<float, Unicolour> BandEdges
        => new() {
            { float.BitDecrement(0.5f), Css.Blue },
            { 0.5f, Css.Green },
        };

    [Fact]
    public void RestoppingAMappedRampKeepsTheMapsRgbInterpolation() {
        ColorRamp mapped = new ColorRamp.Mapped(new RedToBlue());
        ColorRamp restopped = mapped.WithStops(mapped.Stops);

        Assert.Equal(Some((0.5d, 0d, 0.5d)), restopped.At(Fraction.Half).Map(static color => color.Rgb.Tuple));
    }

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(BandEdges))]
    public void BandsUseMidpointColorsAndSwitchAtTheStartOfTheNewBand(float at, Unicolour expected) {
        ColorRamp ramp = new ColorRamp.Stepped([
            new RampStop(Css.Red, Fraction.MinValue),
            new RampStop(Css.Blue, Fraction.Clamped(0.2f)),
            new RampStop(Css.Green, Fraction.Clamped(0.65f)),
        ]);

        Assert.Equal(Some(expected), ramp.Banded(2).At(Fraction.Clamped(at)));
    }
}
