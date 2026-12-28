using CsCheck;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests.Sheets;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SheetsTests {

    // --- [DRAWING_SPACE]

    [Fact]
    public void EachSheetKeepsTheDrawingSpaceItsStandardTabulates()
        => Assert.All(Seq<(SheetSize Size, SheetOrientation Orientation, decimal Width, decimal Height)>(
            (SheetSize.A0, SheetOrientation.Landscape, 1159m, 821m), (SheetSize.A1, SheetOrientation.Landscape, 811m, 574m),
            (SheetSize.A2, SheetOrientation.Landscape, 564m, 400m), (SheetSize.A3, SheetOrientation.Landscape, 390m, 277m),
            (SheetSize.A4, SheetOrientation.Portrait, 180m, 277m)), static row => {
                SheetBounds space = new Sheet(row.Size, row.Orientation).DrawingSpace;

                Assert.Equal((UnitsNet.Length.FromMillimeters(row.Width), UnitsNet.Length.FromMillimeters(row.Height)), (space.Width, space.Height));
            });

    [Fact]
    public void TheShortSideMustLeaveRoomForTheBindingAndTheBorder() {
        _ = Expect.FailedReason(SheetSize.Validated("Strip", UnitsNet.Length.FromMillimeters(300), UnitsNet.Length.FromMillimeters(30), DraftingConvention.Iso), DraftingReason.Range);
        Assert.Equal((UnitsNet.Length.FromMillimeters(31), UnitsNet.Length.FromMillimeters(300)), SheetSize.Validated("Strip",
            UnitsNet.Length.FromMillimeters(300), UnitsNet.Length.FromMillimeters(31), DraftingConvention.Iso).ThrowIfFail().Sides);
    }

    [Fact]
    public void APrinterMayTrimEachEdgeWithinToleranceButNoFurther()
        => Gen.Int[-15, 15].Select(Gen.Int[-15, 15]).Sample(static (horizontal, vertical) =>
            Assert.Equal(
                int.Abs(horizontal) <= 10 && int.Abs(vertical) <= 10
                    ? Some(new Sheet(SheetSize.A4, SheetOrientation.Landscape))
                    : Option<Sheet>.None,
                DraftingConvention.Iso.Match(
                    UnitsNet.Length.FromMillimeters(297 + horizontal / 10m), UnitsNet.Length.FromMillimeters(210 + vertical / 10m), UnitsNet.Length.FromMillimeters(1))));

    [Fact]
    public void AnElongatedSheetJoinsTheShortSideOfOneSizeToTheLongSideOfAnother() {
        SheetSize elongated = SheetSize.A3.Elongated(SheetSize.A1).ThrowIfFail();

        Assert.Equal(("A3.1", (UnitsNet.Length.FromMillimeters(297), UnitsNet.Length.FromMillimeters(841))), (elongated.Name, elongated.Sides));
    }

    // --- [FITTING]

    [Fact]
    public void AModelTakesTheLargestScaleThenTheSmallestSheetHoldingIt() {
        DrawingScale fiftieth = DrawingScale.FromTerms(1, 50).ThrowIfFail();
        DraftingConvention office = DraftingConvention.Iso with { Scales = ScaleSeries.Validated([fiftieth]).ThrowIfFail() };

        Assert.Equal(Some((new Sheet(SheetSize.A3, SheetOrientation.Landscape, office), fiftieth)), office.Fit(UnitsNet.Length.FromMeters(18), UnitsNet.Length.FromMeters(12)));
        Assert.Equal(Some(fiftieth), new Sheet(SheetSize.A3, SheetOrientation.Landscape).FitScale(UnitsNet.Length.FromMeters(18), UnitsNet.Length.FromMeters(12)));
    }

    [Fact]
    public void ASheetRasterizesToTheNearestWholePixelsOfItsTrimmedSize() {
        Sheet a4 = new(SheetSize.A4, SheetOrientation.Portrait);

        Assert.Equal((2480, 3508), a4.Pixels(300d).ThrowIfFail());
        Assert.Equal((2550, 3300), new Sheet(SheetSize.AnsiA, SheetOrientation.Portrait).Pixels(300d).ThrowIfFail());
        Assert.Equal(Some(0d), Expect.FailedReason(a4.Pixels(0d), DraftingReason.Range).SubjectAs<double>());
    }

    // --- [FRAME]

    [Fact]
    public void TheBottomCentringMarkStopsAtTheFrameOnlyWhereItWouldCrossTheTitleBlock()
        => Assert.All(Seq<(Sheet Sheet, decimal Middle, decimal End)>(
            (new(SheetSize.A4, SheetOrientation.Portrait), 105m, 10m),
            (new(SheetSize.A3, SheetOrientation.Landscape), 210m, 20m)), static row => {
                UnitsNet.Length middle = UnitsNet.Length.FromMillimeters(row.Middle);
                (StrokeStyle _, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> points) = Assert.Single(row.Sheet.Frame.Strokes,
                    stroke => stroke.Style.Width == LineWidth.Width070 && stroke.Points.Exists(point => point == (middle, UnitsNet.Length.Zero)));

                Assert.Equal([(middle, UnitsNet.Length.Zero), (middle, UnitsNet.Length.FromMillimeters(row.End))], points);
            });

    // --- [ZONES]

    [Fact]
    public void EachStandardDividesItsSheetsIntoTheZonesItTabulates()
        => Assert.All(Seq<(SheetSize Size, int Long, int Short)>(
            (SheetSize.A0, 24, 16), (SheetSize.A1, 16, 12), (SheetSize.A2, 12, 8), (SheetSize.A3, 8, 6), (SheetSize.A4, 6, 4),
            (SheetSize.AnsiB, 4, 2), (SheetSize.AnsiC, 4, 4), (SheetSize.AnsiD, 8, 4), (SheetSize.AnsiE, 8, 8), (SheetSize.AnsiF, 8, 6)),
            static row => Assert.Equal(row.Long * row.Short, new Sheet(row.Size, SheetOrientation.Landscape).Zones.Count));

    [Theory]
    [InlineData(20, 287, "A1")]
    [InlineData(410, 10, "F8")]
    [InlineData(210, 149, "C5")]
    [InlineData(19, 280, null)]
    [InlineData(400, 9, null)]
    public void IsoZonesStartAtTheTopLeftAndExcludeTheMargins(int x, int y, string? zone)
        => Assert.Equal(Optional(zone), new Sheet(SheetSize.A3, SheetOrientation.Landscape).Locate(UnitsNet.Length.FromMillimeters(x), UnitsNet.Length.FromMillimeters(y)));

    [Fact]
    public void AsmeZoneNumbersRunLeftFromTheLowerRightCorner()
        => Assert.Equal(Some("B4"), new Sheet(SheetSize.AnsiB, SheetOrientation.Landscape).Locate(UnitsNet.Length.FromInches(1), UnitsNet.Length.FromInches(10)));

    [Fact]
    public void EveryZoneContainsThePointsItsReferenceNames() {
        Seq<string> malformed = ["", "A0", "A01", "AB1"];
        Assert.All(Seq(SheetSize.A3, SheetSize.AnsiB, SheetSize.ArchD), size => {
            Sheet sheet = new(size, SheetOrientation.Landscape);

            Assert.All(sheet.Zones, zone => {
                Assert.Equal(Some(zone.Reference), sheet.Locate(zone.Bounds.Center.X, zone.Bounds.Center.Y));
                Assert.Equal(Some(zone.Bounds), sheet.ZoneBounds(zone.Reference));
            });
            Assert.All(malformed, reference => Assert.True(sheet.ZoneBounds(reference).IsNone));
        });
    }

    [Fact]
    public void ARepeatedRowLetterWouldNameTwoZones()
        => Assert.Equal(Some("A"), Expect.FailedReason(ZoneGrid.Validated(
            ZoneDivision.Centered, UnitsNet.Length.FromMillimeters(50), "ABAC", ZoneGrid.Iso5457.Rows, ZoneGrid.Iso5457.Columns, UnitsNet.Length.FromMillimeters(3.5m), allEdges: true),
            DraftingReason.Repeated).SubjectAs<string>());
}
