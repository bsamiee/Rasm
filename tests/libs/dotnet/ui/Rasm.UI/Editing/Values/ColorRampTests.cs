using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.UI.Tests.Editing.Values;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ColorRampTests {

    // --- [SAMPLING]

    [Fact]
    public void AdaptiveStopsRetainTheSourceMapsFullPrecision() {
        ColorRamp ramp = new ColorRamp.Mapped(Colourmaps.Viridis);

        Assert.NotEmpty(ramp.Stops);
        Assert.All(ramp.Stops, static stop => Assert.Equal(Colourmaps.Viridis.Map((float)stop.At).Rgb.Tuple,
            Assert.IsType<ColorValue.Fixed>(stop.Color).Color.Rgb.Tuple));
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
