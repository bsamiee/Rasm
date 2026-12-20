using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Media;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Presentation.Tests.Editing.Values;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ColorRampTests {

    // --- [SAMPLING]

    private sealed class RedToBlue : Colourmap {
        public override Unicolour Map(double x) => Css.Red.Mix(Css.Blue, ColourSpace.Rgb, x);
    }

    [Fact]
    public void RestoppingAMappedRampKeepsTheMapsRgbInterpolation() {
        ColorRamp mapped = new ColorRamp.Mapped(new RedToBlue());
        ColorRamp restopped = mapped.WithStops(mapped.Stops);

        Assert.Equal(Some((0.5d, 0d, 0.5d)), restopped.At(Fraction.Half).Bind(static color => color.Literal).Map(static color => color.Rgb.Tuple));
    }

    // --- [BANDS]

    public static TheoryData<float, Unicolour> BandEdges
        => new() {
            { float.BitDecrement(0.5f), Css.Blue },
            { 0.5f, Css.Green },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(BandEdges))]
    public void BandsUseMidpointColorsAndSwitchAtTheStartOfTheNewBand(float at, Unicolour expected) {
        ColorRamp ramp = new ColorRamp.Stepped([
            new Stop(new ColorValue.Fixed(Css.Red), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(Css.Blue), Fraction.Clamped(0.2f)),
            new Stop(new ColorValue.Fixed(Css.Green), Fraction.Clamped(0.65f)),
        ]);

        Assert.Equal(Some<ColorValue>(new ColorValue.Fixed(expected)), ramp.Banded(2).At(Fraction.Clamped(at)));
    }
}
