using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SheetsTests {

    // --- [STANDARD_SIZES]

    [Fact]
    public void AllStandardSizesHaveNonInvertedFieldsZonesAndFramesInBothOrientations()
        => Assert.All(
            from size in toSeq(SheetSize.Standard.Items)
            from orientation in toSeq(SheetOrientation.Items)
            select new Sheet(size, orientation, size.Convention),
            static sheet => {
                Assert.True(sheet.Extent.Width > UnitsNet.Length.Zero && sheet.Extent.Height > UnitsNet.Length.Zero);
                Assert.True(sheet.Field.Left < sheet.Field.Right);
                Assert.True(sheet.Field.Bottom < sheet.Field.Top);
                Assert.False(sheet.Frame.IsEmpty);
                Assert.True(sheet.Locate((sheet.Field.Left + sheet.Field.Right) / 2, (sheet.Field.Bottom + sheet.Field.Top) / 2).IsSome);
            });

    // --- [CONVENTIONS_AND_CUSTOM_SIZES]

    [Fact]
    public void DraftingConventionRejectsInvalidMeasuresAndEmptyOrRepeatedZoneLetters() {
        Expect.FailedReason(
            DraftingConvention.Validated(UnitsNet.Length.FromMillimeters(-1), UnitsNet.Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
                LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, "ABCD", static (_, _, _) => []),
            DraftingReason.Measure);
        Expect.FailedReason(
            DraftingConvention.Validated(UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
                LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, "", static (_, _, _) => []),
            DraftingReason.NoEntries);
        Expect.FailedReason(
            DraftingConvention.Validated(UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
                LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, "ABA", static (_, _, _) => []),
            DraftingReason.Repeated);
    }

    [Fact]
    public void CustomSheetSizeValidatesNameDimensionsAndNormalizesShortAndLongSides() {
        Expect.FailedReason(SheetSize.Custom.Validated("   ", UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMillimeters(300), DraftingConvention.Iso), DraftingReason.Blank);
        Expect.FailedReason(SheetSize.Custom.Validated("A4", UnitsNet.Length.FromMillimeters(210), UnitsNet.Length.FromMillimeters(297), DraftingConvention.Iso), DraftingReason.Repeated);
        Expect.FailedReason(SheetSize.Custom.Validated("Zero", UnitsNet.Length.Zero, UnitsNet.Length.FromMillimeters(200), DraftingConvention.Iso), DraftingReason.Measure);

        SheetSize.Custom custom = SheetSize.Custom.Validated("  Half  ", UnitsNet.Length.FromMillimeters(300), UnitsNet.Length.FromMillimeters(150), DraftingConvention.Iso).ThrowIfFail();
        Assert.Equal("Half", custom.Name);
        Assert.Equal((UnitsNet.Length.FromMillimeters(150), UnitsNet.Length.FromMillimeters(300)), custom.Sides);
    }

    [Fact]
    public void SmallCustomSheetDoesNotCrashDivisionsOrProduceInvertedField() {
        SheetSize.Custom smallIso = SheetSize.Custom.Validated("MiniIso", UnitsNet.Length.FromMillimeters(40), UnitsNet.Length.FromMillimeters(40), DraftingConvention.Iso).ThrowIfFail();
        Sheet isoSheet = new(smallIso, SheetOrientation.Portrait, DraftingConvention.Iso);
        Assert.True(isoSheet.Field.Left < isoSheet.Field.Right);
        Assert.True(isoSheet.Field.Bottom < isoSheet.Field.Top);
        Assert.True(isoSheet.Zones.Columns.IsEmpty);
        Assert.True(isoSheet.Zones.Rows.IsEmpty);
        Assert.Equal(Some("A1"), isoSheet.Locate(UnitsNet.Length.FromMillimeters(25), UnitsNet.Length.FromMillimeters(20)));
        Assert.False(isoSheet.Frame.IsEmpty);

        Expect.FailedReason(
            SheetSize.Custom.Validated("TooSmallForNcs", UnitsNet.Length.FromMillimeters(40), UnitsNet.Length.FromMillimeters(40), DraftingConvention.Ncs),
            DraftingReason.Measure);
        Expect.FailedReason(
            SheetSize.Custom.Validated("TooSmallForIso", UnitsNet.Length.FromMillimeters(30), UnitsNet.Length.FromMillimeters(30), DraftingConvention.Iso),
            DraftingReason.Measure);

        Sheet mismatchedNcs = new(smallIso, SheetOrientation.Portrait, DraftingConvention.Ncs);
        Assert.Equal(mismatchedNcs.Field.Left, mismatchedNcs.Field.Right);
        Assert.True(mismatchedNcs.Field.Bottom < mismatchedNcs.Field.Top);
        Assert.True(mismatchedNcs.Zones.Columns.IsEmpty);
        Assert.True(mismatchedNcs.Zones.Rows.IsEmpty);
    }

    // --- [ZONES_LOCATE_AND_MATCH]

    [Fact]
    public void LocateFollowsConventionDirectionAndRejectsOutsideDrawingField() {
        Sheet isoA3 = new(SheetSize.Standard.A3, SheetOrientation.Landscape, DraftingConvention.Iso);
        Assert.True(isoA3.Zones.AllEdges);
        Assert.Equal(Some("A1"), isoA3.Locate(isoA3.Field.Left, isoA3.Field.Top));
        Assert.Equal(Some("F8"), isoA3.Locate(isoA3.Field.Right, isoA3.Field.Bottom));
        Assert.True(isoA3.Locate(UnitsNet.Length.FromMillimeters(5), isoA3.Field.Top).IsNone);

        Sheet isoA4 = new(SheetSize.Standard.A4, SheetOrientation.Portrait, DraftingConvention.Iso);
        Assert.False(isoA4.Zones.AllEdges);
        Assert.Equal(isoA3, isoA4 with { Size = SheetSize.Standard.A3, Orientation = SheetOrientation.Landscape });
        Assert.Equal(isoA3.Field, (isoA4 with { Size = SheetSize.Standard.A3, Orientation = SheetOrientation.Landscape }).Field);

        Sheet asmeB = new(SheetSize.Standard.AnsiB, SheetOrientation.Landscape, DraftingConvention.Asme);
        Assert.Equal(Some("A1"), asmeB.Locate(asmeB.Field.Right, asmeB.Field.Bottom));
    }

    [Fact]
    public void ZoneGridRepeatsLettersBeyondAlphabetLength() {
        ZoneGrid grid = new([], toSeq(Enumerable.Repeat(UnitsNet.Length.FromMillimeters(10), 25)), DraftingConvention.Ncs, AllEdges: true);
        Assert.Equal("A", grid.Row(0));
        Assert.Equal("Z", grid.Row(23));
        Assert.Equal("AA", grid.Row(24));
        Assert.Equal("BB", grid.Row(25));
    }

    [Fact]
    public void MatchFindsStandardSheetInPortraitLandscapeAndWithinTolerance() {
        Seq<SheetSize> catalog = toSeq<SheetSize>(SheetSize.Standard.Items);
        Option<Sheet> portraitA4 = Sheet.Match(catalog, UnitsNet.Length.FromMillimeters(210), UnitsNet.Length.FromMillimeters(297), UnitsNet.Length.FromMillimeters(0.5m));
        Option<Sheet> landscapeA4 = Sheet.Match(catalog, UnitsNet.Length.FromMillimeters(297.2m), UnitsNet.Length.FromMillimeters(209.8m), UnitsNet.Length.FromMillimeters(0.5m));
        Option<Sheet> missed = Sheet.Match(catalog, UnitsNet.Length.FromMillimeters(215), UnitsNet.Length.FromMillimeters(297), UnitsNet.Length.FromMillimeters(0.5m));

        Assert.Equal(Some(new Sheet(SheetSize.Standard.A4, SheetOrientation.Portrait, DraftingConvention.Iso)), portraitA4);
        Assert.Equal(Some(new Sheet(SheetSize.Standard.A4, SheetOrientation.Landscape, DraftingConvention.Iso)), landscapeA4);
        Assert.True(missed.IsNone);
    }
}
