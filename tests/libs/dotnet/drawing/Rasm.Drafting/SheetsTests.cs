using System.ComponentModel;
using CsCheck;
using Rasm.Testing;
using UnitsNet.Units;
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

    [Fact]
    public void ConventionsExposeTheirMeasurementSystemOrientationAndSafeDivisions() {
        Assert.Equal((LengthUnit.Millimeter, true, TextOrientation.Aligned), (DraftingConvention.Iso.Unit, DraftingConvention.Iso.IsMetric, DraftingConvention.Iso.TextOrientation));
        Assert.Equal((LengthUnit.Inch, false, TextOrientation.Unidirectional), (DraftingConvention.Asme.Unit, DraftingConvention.Asme.IsMetric, DraftingConvention.Asme.TextOrientation));
        Assert.Equal((LengthUnit.Inch, false, TextOrientation.Aligned), (DraftingConvention.Ncs.Unit, DraftingConvention.Ncs.IsMetric, DraftingConvention.Ncs.TextOrientation));
        Assert.Empty(DraftingConvention.Asme.Divisions(UnitsNet.Length.Zero, UnitsNet.Length.Zero, UnitsNet.Length.Zero));
        Assert.Equal(["A"], DraftingConvention.Validated(
            UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.FromMillimeters(10), ListSortDirection.Descending, ListSortDirection.Ascending,
            LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, "ABAC", DraftingConvention.Iso.Divisions)
            .RequireFailure().Single<DraftingReason.Repeated>().Names);
    }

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
    public void ZoneBoundsInvertLocateForEveryCellAcrossAllConventionsAndRejectMalformedReferences()
        => Assert.All(Seq(
            SheetSize.Standard.A3.Sheet(SheetOrientation.Landscape),
            SheetSize.Standard.AnsiB.Sheet(SheetOrientation.Landscape),
            SheetSize.Standard.ArchD.Sheet(SheetOrientation.Landscape)), static sheet => {
                Assert.All(
                    from row in Range(0, sheet.RowCount)
                    from column in Range(0, sheet.ColumnCount)
                    select (row, column),
                    cell => {
                        Option<(UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top)> bounds = sheet.ZoneBounds(cell.row, cell.column);

                        Assert.True(bounds.IsSome);
                        Assert.Equal(bounds, bounds.Bind(box => sheet.Locate((box.Left + box.Right) / 2, (box.Bottom + box.Top) / 2)).Bind(sheet.ZoneBounds));
                    });
                Assert.True(sheet.ZoneBounds("").IsNone);
                Assert.True(sheet.ZoneBounds("A0").IsNone);
                Assert.True(sheet.ZoneBounds("A01").IsNone);
                Assert.True(sheet.ZoneBounds("AB1").IsNone);
                Assert.True(sheet.ZoneBounds(new string('A', 1000) + "1").IsNone);
            });

    [Fact]
    public void SheetFittingAndRasterizationSelectTheSmallestSheetAndExactPixelDimensions() {
        Sheet a4 = SheetSize.Standard.A4.Sheet(SheetOrientation.Portrait);
        Sheet a3 = SheetSize.Standard.A3.Sheet(SheetOrientation.Landscape);

        Assert.Equal(Some(DrawingScale.FromTerms(1, 50).ThrowIfFail()),
            a3.FitScale(ScaleSeries.Iso5455, UnitsNet.Length.FromMeters(18), UnitsNet.Length.FromMeters(12)));
        Assert.Equal(Some(a3), Sheet.Fit(SheetSize.Series(DraftingConvention.Iso), DrawingScale.FromTerms(1, 50).ThrowIfFail(),
            UnitsNet.Length.FromMeters(18), UnitsNet.Length.FromMeters(12)));
        Assert.Equal((2480, 3508), a4.Pixels(300d).ThrowIfFail());
        Assert.Equal((2550, 3300), SheetSize.Standard.AnsiA.Sheet(SheetOrientation.Portrait).Pixels(300d).ThrowIfFail());
        Assert.Equal(0d, a4.Pixels(0d).RequireFailure().Single<DraftingReason.PixelDensity>().Density);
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
