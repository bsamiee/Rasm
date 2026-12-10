using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SheetsTests {

    // --- [STANDARD_SIZES]

    [Fact]
    public void AllStandardSizesHaveNonInvertedFieldsZonesAndFramesInBothOrientations() {
        Assert.Equal(16, SheetSize.Standard.Items.Count);
        foreach (SheetSize.Standard size in SheetSize.Standard.Items) {
            foreach (SheetOrientation orientation in SheetOrientation.Items) {
                Sheet sheet = new(size, orientation, size.Convention);
                Assert.True(sheet.Extent.Width > Length.Zero && sheet.Extent.Height > Length.Zero);
                Assert.True(sheet.Field.Left < sheet.Field.Right);
                Assert.True(sheet.Field.Bottom < sheet.Field.Top);
                Assert.False(sheet.Frame.IsEmpty);
                Assert.True(sheet.Locate((sheet.Field.Left + sheet.Field.Right) / 2, (sheet.Field.Bottom + sheet.Field.Top) / 2).IsSome);
            }
        }
    }

    // --- [CONVENTIONS_AND_CUSTOM_SIZES]

    [Fact]
    public void DraftingConventionRejectsInvalidMeasuresAndEmptyOrRepeatedZoneLetters() {
        Expect.FailedReason(
            DraftingConvention.Validated(Length.FromMillimeters(-1), Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
                LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, "ABCD", static (_, _, _) => []),
            DraftingReason.Measure);
        Expect.FailedReason(
            DraftingConvention.Validated(Length.FromMillimeters(10), Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
                LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, "", static (_, _, _) => []),
            DraftingReason.Repeated);
        Expect.FailedReason(
            DraftingConvention.Validated(Length.FromMillimeters(10), Length.FromMillimeters(10), rowsFromTop: true, columnsFromRight: false,
                LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, "ABA", static (_, _, _) => []),
            DraftingReason.Repeated);
    }

    [Fact]
    public void CustomSheetSizeValidatesNameDimensionsAndNormalizesShortAndLongSides() {
        Expect.FailedReason(SheetSize.Custom.Validated("   ", Length.FromMillimeters(200), Length.FromMillimeters(300), DraftingConvention.Iso), DraftingReason.Blank);
        Expect.FailedReason(SheetSize.Custom.Validated("A4", Length.FromMillimeters(210), Length.FromMillimeters(297), DraftingConvention.Iso), DraftingReason.Repeated);
        Expect.FailedReason(SheetSize.Custom.Validated("Zero", Length.Zero, Length.FromMillimeters(200), DraftingConvention.Iso), DraftingReason.Measure);

        SheetSize.Custom custom = SheetSize.Custom.Validated("  Half  ", Length.FromMillimeters(300), Length.FromMillimeters(150), DraftingConvention.Iso).ThrowIfFail();
        Assert.Equal("Half", custom.Name);
        Assert.Equal((Length.FromMillimeters(150), Length.FromMillimeters(300)), custom.Sides);
    }

    [Fact]
    public void SmallCustomSheetDoesNotCrashDivisionsOrProduceInvertedField() {
        SheetSize.Custom smallIso = SheetSize.Custom.Validated("MiniIso", Length.FromMillimeters(40), Length.FromMillimeters(40), DraftingConvention.Iso).ThrowIfFail();
        Sheet isoSheet = new(smallIso, SheetOrientation.Portrait, DraftingConvention.Iso);
        Assert.True(isoSheet.Field.Left < isoSheet.Field.Right);
        Assert.True(isoSheet.Field.Bottom < isoSheet.Field.Top);
        Assert.True(isoSheet.Zones.Columns.IsEmpty);
        Assert.True(isoSheet.Zones.Rows.IsEmpty);
        Assert.Equal(Some("A1"), isoSheet.Locate(Length.FromMillimeters(25), Length.FromMillimeters(20)));
        Assert.False(isoSheet.Frame.IsEmpty);

        Expect.FailedReason(
            SheetSize.Custom.Validated("TooSmallForNcs", Length.FromMillimeters(40), Length.FromMillimeters(40), DraftingConvention.Ncs),
            DraftingReason.Measure);
        Expect.FailedReason(
            SheetSize.Custom.Validated("TooSmallForIso", Length.FromMillimeters(30), Length.FromMillimeters(30), DraftingConvention.Iso),
            DraftingReason.Measure);

        Sheet mismatchedNcs = new(smallIso, SheetOrientation.Portrait, DraftingConvention.Ncs);
        Assert.True(mismatchedNcs.Field.Left <= mismatchedNcs.Field.Right);
        Assert.True(mismatchedNcs.Field.Bottom <= mismatchedNcs.Field.Top);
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
        Assert.True(isoA3.Locate(Length.FromMillimeters(5), isoA3.Field.Top).IsNone);

        Sheet isoA4 = new(SheetSize.Standard.A4, SheetOrientation.Portrait, DraftingConvention.Iso);
        Assert.False(isoA4.Zones.AllEdges);

        Sheet asmeB = new(SheetSize.Standard.AnsiB, SheetOrientation.Landscape, DraftingConvention.Asme);
        Assert.Equal(Some("A1"), asmeB.Locate(asmeB.Field.Right, asmeB.Field.Bottom));
    }

    [Fact]
    public void ZoneGridRepeatsLettersBeyondAlphabetLength() {
        ZoneGrid grid = new([], toSeq(Enumerable.Repeat(Length.FromMillimeters(10), 25)), DraftingConvention.Ncs, AllEdges: true);
        Assert.Equal("A", grid.Row(0));
        Assert.Equal("Z", grid.Row(23));
        Assert.Equal("AA", grid.Row(24));
        Assert.Equal("BB", grid.Row(25));
    }

    [Fact]
    public void MatchFindsStandardSheetInPortraitLandscapeAndWithinTolerance() {
        Seq<SheetSize> catalog = toSeq<SheetSize>(SheetSize.Standard.Items);
        Option<Sheet> portraitA4 = Sheet.Match(catalog, Length.FromMillimeters(210), Length.FromMillimeters(297), Length.FromMillimeters(0.5m));
        Option<Sheet> landscapeA4 = Sheet.Match(catalog, Length.FromMillimeters(297.2m), Length.FromMillimeters(209.8m), Length.FromMillimeters(0.5m));
        Option<Sheet> missed = Sheet.Match(catalog, Length.FromMillimeters(215), Length.FromMillimeters(297), Length.FromMillimeters(0.5m));

        Assert.Equal(Some(new Sheet(SheetSize.Standard.A4, SheetOrientation.Portrait, DraftingConvention.Iso)), portraitA4);
        Assert.Equal(Some(new Sheet(SheetSize.Standard.A4, SheetOrientation.Landscape, DraftingConvention.Iso)), landscapeA4);
        Assert.True(missed.IsNone);
    }
}
