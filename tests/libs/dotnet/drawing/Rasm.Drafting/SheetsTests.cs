using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SheetsTests {

    // --- [DRAWING_FIELD]

    [Fact]
    public void TheShortSideMustLeaveRoomForTheBindingAndTheBorder() {
        Assert.Equal(UnitsNet.Length.FromMillimeters(30), SheetSize.Custom.Validated("Strip", UnitsNet.Length.FromMillimeters(300),
            UnitsNet.Length.FromMillimeters(30), DraftingConvention.Iso).RequireFailure().Single<DraftingReason.Extent>().Height);
        Assert.Equal((UnitsNet.Length.FromMillimeters(31), UnitsNet.Length.FromMillimeters(300)), SheetSize.Custom.Validated("Strip",
            UnitsNet.Length.FromMillimeters(300), UnitsNet.Length.FromMillimeters(31), DraftingConvention.Iso).ThrowIfFail().Sides);
    }

    [Fact]
    public void APrinterMayTrimEachEdgeWithinToleranceButNoFurther()
        => Gen.Int[-15, 15].Select(Gen.Int[-15, 15]).Sample(static (horizontal, vertical) =>
            Assert.Equal(
                int.Abs(horizontal) <= 10 && int.Abs(vertical) <= 10
                    ? Some(new Sheet(SheetSize.Standard.A4, SheetOrientation.Landscape, DraftingConvention.Iso))
                    : Option<Sheet>.None,
                Sheet.Match([SheetSize.Standard.A3, SheetSize.Standard.A4],
                    UnitsNet.Length.FromMillimeters(297 + horizontal / 10m), UnitsNet.Length.FromMillimeters(210 + vertical / 10m), UnitsNet.Length.FromMillimeters(1))));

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
    public void TheBottomCentringMarkStopsAtTheFrameOnlyWhereItWouldCrossTheTitleBlock()
        => Assert.All(Seq<(Sheet Sheet, decimal Middle, decimal End)>(
            (new(SheetSize.Standard.A4, SheetOrientation.Portrait, DraftingConvention.Iso), 105m, 10m),
            (new(SheetSize.Standard.A3, SheetOrientation.Landscape, DraftingConvention.Iso), 210m, 20m)), static row => {
                UnitsNet.Length middle = UnitsNet.Length.FromMillimeters(row.Middle);
                FrameMark.Stroke mark = Assert.Single(row.Sheet.Frame.OfType<FrameMark.Stroke>(),
                    stroke => stroke.Weight == LineWeight.ExtraWide && stroke.Points.Exists(point => point == (middle, UnitsNet.Length.Zero)));

                Assert.Equal([(middle, UnitsNet.Length.Zero), (middle, UnitsNet.Length.FromMillimeters(row.End))], mark.Points);
            });
}
