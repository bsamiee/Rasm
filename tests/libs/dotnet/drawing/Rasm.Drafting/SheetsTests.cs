using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SheetsTests {

    // --- [DRAWING_FIELD]

    [Theory]
    [InlineData(30)]
    [InlineData(29)]
    public void BothOrientationsMustLeaveSpaceBetweenTheBindingAndTheBorder(int side)
        => Assert.Equal(UnitsNet.Length.FromMillimeters(side), SheetSize.Custom.Validated("Strip", UnitsNet.Length.FromMillimeters(300),
            UnitsNet.Length.FromMillimeters(side), DraftingConvention.Iso).RequireFailure().Single<DraftingReason.Extent>().Height);

    [Fact]
    public void APrinterMayTrimBothEdgesWithinToleranceButCannotChangeTheOrientation()
        => Gen.Int[-9, 9].Select(Gen.Int[-9, 9]).Sample(static (horizontal, vertical) => {
            Option<Sheet> match = Sheet.Match([SheetSize.Standard.A3, SheetSize.Standard.A4],
                UnitsNet.Length.FromMillimeters(297 + horizontal / 10m), UnitsNet.Length.FromMillimeters(210 + vertical / 10m), UnitsNet.Length.FromMillimeters(1));

            Assert.Equal(Some(new Sheet(SheetSize.Standard.A4, SheetOrientation.Landscape, DraftingConvention.Iso)), match);
        });

    // --- [ZONES]

    [Theory]
    [InlineData(20, 287, "A1")]
    [InlineData(410, 10, "F8")]
    [InlineData(210, 149, "C5")]
    [InlineData(19, 280, null)]
    [InlineData(400, 9, null)]
    public void IsoZonesStartAtTheTopLeftAndExcludeTheMargins(int x, int y, string? zone) {
        Sheet sheet = new(SheetSize.Standard.A3, SheetOrientation.Landscape, DraftingConvention.Iso);

        Assert.Equal(Optional(zone), sheet.Locate(UnitsNet.Length.FromMillimeters(x), UnitsNet.Length.FromMillimeters(y)));
    }

    [Fact]
    public void AsmeZoneNumbersRunLeftFromTheLowerRightCorner() {
        Sheet sheet = new(SheetSize.Standard.AnsiB, SheetOrientation.Landscape, DraftingConvention.Asme);

        Assert.Equal(Some("B4"), sheet.Locate(UnitsNet.Length.FromInches(1), UnitsNet.Length.FromInches(10)));
    }

    [Fact]
    public void TheBottomCenterMarkStopsAtTheFrameWhereItWouldCrossTheTitleBlock() {
        Sheet sheet = new(SheetSize.Standard.A4, SheetOrientation.Portrait, DraftingConvention.Iso);
        UnitsNet.Length middle = UnitsNet.Length.FromMillimeters(105);
        FrameMark.Stroke mark = Assert.Single(sheet.Frame.OfType<FrameMark.Stroke>(), stroke => stroke.Points.Exists(point => point == (middle, UnitsNet.Length.Zero)));

        Assert.Equal([(middle, UnitsNet.Length.Zero), (middle, UnitsNet.Length.FromMillimeters(10))], mark.Points);
    }
}
