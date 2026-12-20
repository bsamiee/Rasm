using CsCheck;
using Rasm.Presentation.Media;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Presentation.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ColorValueTests {
    [Fact]
    public void AnIdentityAdjustmentPreservesWideGamutCoordinates()
        => Gen.Int[1, 254].Sample(static channel => {
            Unicolour original = new(new Configuration(RgbConfiguration.DisplayP3), ColourSpace.Rgb, channel / 255d, 0.25d, 0.75d);
            ColorValue adjusted = new ColorValue.Relative(new ColorValue.Fixed(original), ColourSpace.Rgb);
            Unicolour literal = Assert.Single(adjusted.Literal.ToSeq());

            Assert.Equal(original.Rgb.Tuple, literal.ConvertToConfiguration(original.Configuration).Rgb.Tuple);
        });
}
