using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SheetsTests {

    // --- [DRAWING_SPACE]

    [Fact]
    public void EachSheetKeepsTheDrawingSpaceItsStandardTabulates()
        => Assert.All(Seq<(SheetSize.Standard Size, SheetOrientation Orientation, decimal Width, decimal Height)>(
            (SheetSize.Standard.A0, SheetOrientation.Landscape, 1159m, 821m), (SheetSize.Standard.A1, SheetOrientation.Landscape, 811m, 574m),
            (SheetSize.Standard.A2, SheetOrientation.Landscape, 564m, 400m), (SheetSize.Standard.A3, SheetOrientation.Landscape, 390m, 277m),
            (SheetSize.Standard.A4, SheetOrientation.Portrait, 180m, 277m)), static row => {
                SheetBounds space = new Sheet(row.Size, row.Orientation).DrawingSpace;

                Assert.Equal((UnitsNet.Length.FromMillimeters(row.Width), UnitsNet.Length.FromMillimeters(row.Height)), (space.Width, space.Height));
            });

    [Fact]
    public void TheShortSideMustLeaveRoomForTheBindingAndTheBorder() {
        _ = Expect.FailedReason(SheetSize.Custom.Validated("Strip", UnitsNet.Length.FromMillimeters(300), UnitsNet.Length.FromMillimeters(30), DraftingConvention.Iso), DraftingReason.Range);
        Assert.Equal((UnitsNet.Length.FromMillimeters(31), UnitsNet.Length.FromMillimeters(300)), SheetSize.Custom.Validated("Strip",
            UnitsNet.Length.FromMillimeters(300), UnitsNet.Length.FromMillimeters(31), DraftingConvention.Iso).ThrowIfFail().Sides);
    }

    [Fact]
    public void APrinterMayTrimEachEdgeWithinToleranceButNoFurther()
        => Gen.Int[-15, 15].Select(Gen.Int[-15, 15]).Sample(static (horizontal, vertical) =>
            Assert.Equal(
                int.Abs(horizontal) <= 10 && int.Abs(vertical) <= 10
                    ? Some(new Sheet(SheetSize.Standard.A4, SheetOrientation.Landscape))
                    : Option<Sheet>.None,
                Sheet.Match([SheetSize.Standard.A3, SheetSize.Standard.A4],
                    UnitsNet.Length.FromMillimeters(297 + horizontal / 10m), UnitsNet.Length.FromMillimeters(210 + vertical / 10m), UnitsNet.Length.FromMillimeters(1))));

    [Fact]
    public void AnElongatedSheetJoinsTheShortSideOfOneSizeToTheLongSideOfAnother() {
        SheetSize.Custom elongated = SheetSize.Custom.Elongated(SheetSize.Standard.A3, SheetSize.Standard.A1).ThrowIfFail();

        Assert.Equal(("A3.1", (UnitsNet.Length.FromMillimeters(297), UnitsNet.Length.FromMillimeters(841))), (elongated.Name, elongated.Sides));
        _ = Expect.FailedReason(SheetSize.Custom.Elongated(SheetSize.Standard.A1, SheetSize.Standard.A3), DraftingReason.Order);
    }

    // --- [FITTING]

    [Fact]
    public void AModelTakesTheLargestScaleThenTheSmallestSheetHoldingIt() {
        DrawingScale fiftieth = DrawingScale.FromTerms(1, 50).ThrowIfFail();
        Sheet a3 = new(SheetSize.Standard.A3, SheetOrientation.Landscape);

        Assert.Equal(Some((a3, fiftieth)), Sheet.Fit(DraftingConvention.Iso.Sizes, ScaleSeries.Validated([fiftieth]).ThrowIfFail(),
            UnitsNet.Length.FromMeters(18), UnitsNet.Length.FromMeters(12)));
        Assert.Equal(Some(fiftieth), a3.FitScale(ScaleSeries.Iso5455, UnitsNet.Length.FromMeters(18), UnitsNet.Length.FromMeters(12)));
    }

    [Fact]
    public void ASheetRasterizesToTheNearestWholePixelsOfItsTrimmedSize() {
        Assert.Equal((2480, 3508), new Sheet(SheetSize.Standard.A4, SheetOrientation.Portrait).Pixels(300d).ThrowIfFail());
        Assert.Equal((2550, 3300), new Sheet(SheetSize.Standard.AnsiA, SheetOrientation.Portrait).Pixels(300d).ThrowIfFail());
        _ = Expect.FailedReason(new Sheet(SheetSize.Standard.A4, SheetOrientation.Portrait).Pixels(0d), DraftingReason.Range);
    }

    // --- [FRAME]

    [Fact]
    public void AnIsoFrameKeepsItsPensOnEverySheet()
        => Assert.All(DraftingConvention.Iso.Sizes, static size => {
            Sheet sheet = new(size, SheetOrientation.Landscape);

            Assert.Equal(LineWidth.Width070, sheet.Frame.Strokes[0].Width);
            Assert.Equal([LineWidth.Width035, LineWidth.Width070], sheet.Frame.Strokes.Map(static stroke => stroke.Width).Distinct().Order());
        });

    [Fact]
    public void TheBottomCentringMarkStopsAtTheFrameOnlyWhereItWouldCrossTheTitleBlock()
        => Assert.All(Seq<(Sheet Sheet, decimal Middle, decimal End)>(
            (new(SheetSize.Standard.A4, SheetOrientation.Portrait), 105m, 10m),
            (new(SheetSize.Standard.A3, SheetOrientation.Landscape), 210m, 20m)), static row => {
                UnitsNet.Length middle = UnitsNet.Length.FromMillimeters(row.Middle);
                (LineWidth _, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> points) = Assert.Single(row.Sheet.Frame.Strokes,
                    stroke => stroke.Width == LineWidth.Width070 && stroke.Points.Exists(point => point == (middle, UnitsNet.Length.Zero)));

                Assert.Equal([(middle, UnitsNet.Length.Zero), (middle, UnitsNet.Length.FromMillimeters(row.End))], points);
            });

    // --- [ZONES]

    [Fact]
    public void EachStandardDividesItsSheetsIntoTheZonesItTabulates()
        => Assert.All(Seq<(SheetSize.Standard Size, int Long, int Short)>(
            (SheetSize.Standard.A0, 24, 16), (SheetSize.Standard.A1, 16, 12), (SheetSize.Standard.A2, 12, 8), (SheetSize.Standard.A3, 8, 6), (SheetSize.Standard.A4, 6, 4),
            (SheetSize.Standard.AnsiB, 4, 2), (SheetSize.Standard.AnsiC, 4, 4), (SheetSize.Standard.AnsiD, 8, 4), (SheetSize.Standard.AnsiE, 8, 8), (SheetSize.Standard.AnsiF, 8, 6)),
            static row => Assert.Equal(row.Long * row.Short, new Sheet(row.Size, SheetOrientation.Landscape).Zones.Count));

    [Theory]
    [InlineData(20, 287, "A1")]
    [InlineData(410, 10, "F8")]
    [InlineData(210, 149, "C5")]
    [InlineData(19, 280, null)]
    [InlineData(400, 9, null)]
    public void IsoZonesStartAtTheTopLeftAndExcludeTheMargins(int x, int y, string? zone)
        => Assert.Equal(Optional(zone), new Sheet(SheetSize.Standard.A3, SheetOrientation.Landscape).Locate(UnitsNet.Length.FromMillimeters(x), UnitsNet.Length.FromMillimeters(y)));

    [Fact]
    public void AsmeZoneNumbersRunLeftFromTheLowerRightCorner()
        => Assert.Equal(Some("B4"), new Sheet(SheetSize.Standard.AnsiB, SheetOrientation.Landscape).Locate(UnitsNet.Length.FromInches(1), UnitsNet.Length.FromInches(10)));

    [Fact]
    public void EveryZoneContainsThePointsItsReferenceNames()
        => Assert.All(Seq(SheetSize.Standard.A3, SheetSize.Standard.AnsiB, SheetSize.Standard.ArchD), static size => {
            Sheet sheet = new(size, SheetOrientation.Landscape);

            Assert.All(sheet.Zones, zone => {
                Assert.Equal(Some(zone.Reference), sheet.Locate(zone.Bounds.Center.X, zone.Bounds.Center.Y));
                Assert.Equal(Some(zone.Bounds), sheet.ZoneBounds(zone.Reference));
            });
            Assert.True(sheet.ZoneBounds("A01").IsNone);
        });

    [Fact]
    public void ARepeatedRowLetterWouldNameTwoZones()
        => Assert.Equal(Some("A"), Expect.FailedReason(ZoneGrid.Validated(
            ZoneDivision.Centered, UnitsNet.Length.FromMillimeters(50), "ABAC", ZoneGrid.Iso5457.Rows, ZoneGrid.Iso5457.Columns, UnitsNet.Length.FromMillimeters(3.5m), true),
            DraftingReason.Repeated).SubjectAs<string>());
}
