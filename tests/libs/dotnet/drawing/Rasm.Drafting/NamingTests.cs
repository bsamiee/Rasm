using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NamingTests {

    // --- [FIELDS]

    [Fact]
    public void LayerAncestorsSkipAbsentMinorGroupsWithoutPromotingStatusToAMinorGroup() {
        StandardName layer = StandardName.From(NamingStandard.Ncs, "A-WALL-FULL-N").ThrowIfFail();

        Assert.Equal(["A-WALL", "A-WALL-FULL", "A-WALL-FULL-N"], layer.Path.Map(static parent => parent.Text));
    }

    [Theory]
    [InlineData("A-101-")]
    [InlineData("A-101R1")]
    [InlineData("A-1O1")]
    [InlineData("1-101")]
    public void AStraySeparatorOrMisplacedCharacterCannotBecomeASheetNumber(string text)
        => Assert.Equal(text, StandardName.From(NamingStandard.Uds, text).RequireFailure().Single<DraftingReason.NameBroken>().Text);

    [Fact]
    public void ASecondSequenceWouldLeaveSheetRenumberingAmbiguous() {
        NameField floor = new("floor", FieldRole.Sequence, 1, Some(2), Obligation.Mandatory, "0123456789");

        DraftingReason.Repeated rejected = NamingStandard.Validated("Tower", new NameLayout.Delimited('-'), [floor, floor with { Key = "sheet" }])
            .RequireFailure().Single<DraftingReason.Repeated>();

        Assert.Equal(["floor", "sheet"], rejected.Names);
    }

    [Fact]
    public void DelimitedParsingSkipsOptionalFieldsByCharacterSetNotWidthAlone() {
        NamingStandard standard = NamingStandard.Validated("Mixed", new NameLayout.Delimited('-'), [
            new("prefix", FieldRole.Code, 2, Some(2), Obligation.Mandatory, "ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
            new("zone", FieldRole.Code, 2, Some(2), Obligation.Optional, "0123456789"),
            new("phase", FieldRole.Code, 2, Some(2), Obligation.Optional, "ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
        ]).ThrowIfFail();
        StandardName parsed = StandardName.From(standard, "AB-CD").ThrowIfFail();

        Assert.Equal(Some("AB"), parsed.Find("prefix"));
        Assert.True(parsed.Find("zone").IsNone);
        Assert.Equal(Some("CD"), parsed.Find("phase"));
        Assert.Equal(0, NamingStandard.Validated("EmptyAlphabet", new NameLayout.Delimited('-'), [
            new("code", FieldRole.Code, 1, Some(2), Obligation.Mandatory, ""),
        ]).RequireFailure().Single<DraftingReason.InvalidField>().Index);
    }

    [Fact]
    public void StandardNamesSupportKeyLookupTypedAccessorsDetectionAndSequenceReplacement() {
        StandardName sheet = StandardName.From(NamingStandard.Uds, "A-109-R1").ThrowIfFail();
        StandardName same = StandardName.From(NamingStandard.Uds, "A-109-R1").ThrowIfFail();
        StandardName iso = StandardName.From(NamingStandard.Iso19650, "PRJ-ORG-ZZ-01-DR-A-9").ThrowIfFail();

        Assert.Equal(sheet, same);
        Assert.Equal(sheet.GetHashCode(), same.GetHashCode());
        Assert.Equal(Some(Discipline.Architectural), sheet.Designator);
        Assert.Equal(Some(9), sheet.Sequence);
        Assert.Equal(Some("R1"), sheet.Find("suffix"));
        Assert.Equal("A-103-R1", sheet.WithSequence(3).ThrowIfFail().Text);
        Assert.Equal("A-109", sheet.WithField(NamingStandard.Uds.Field("suffix").IfNone(NamingStandard.Uds.Fields[3]), None).ThrowIfFail().Text);
        Assert.True(sheet.WithSequence(100).IsFail);
        Assert.Equal("PRJ-ORG-ZZ-01-DR-A-10", iso.WithSequence(10).ThrowIfFail().Text);
        Assert.Equal(Some(NamingStandard.Uds), StandardName.Detect([NamingStandard.Iso19650, NamingStandard.Uds], "A-101").Map(static found => found.Standard));
    }

    // --- [SHEET_ORDER]

    [Fact]
    public void EachSeriesCountsItsOwnSheetsInNumericOrderRegardlessOfPadding()
        => Gen.Int[1, 9].Select(Gen.Int[10, 99]).Sample(static (first, last) => {
            StandardName early = StandardName.From(NamingStandard.Iso19650, string.Create(CultureInfo.InvariantCulture, $"P-O-Z-1-D-A-{first}")).ThrowIfFail();
            StandardName late = StandardName.From(NamingStandard.Iso19650, string.Create(CultureInfo.InvariantCulture, $"P-O-Z-1-D-A-{last:000}")).ThrowIfFail();
            StandardName other = StandardName.From(NamingStandard.Iso19650, "P-O-Z-2-D-A-1").ThrowIfFail();

            Assert.Equal([("plan", 1, 2), ("section", 2, 2), ("roof", 1, 1)], StandardName.Positions([("section", late), ("roof", other), ("plan", early)]));
        });

    [Fact]
    public void TheSheetIndexFollowsDisciplineOrderBeforeTheSheetTypeAndSequence() {
        Seq<(string Sheet, StandardName Number)> sheets = Seq("A-101", "S-902", "G-202", "S-103")
            .Map(static text => (text, StandardName.From(NamingStandard.Uds, text).ThrowIfFail()));

        Assert.Equal(["G-202", "S-103", "S-902", "A-101"], StandardName.Positions(sheets).Map(static position => position.Sheet));
    }

    [Fact]
    public void InsertingASuffixSheetDoesNotConsumeTheNextNumberOrReorderOtherDisciplines() {
        Seq<(int Sheet, StandardName Number)> pages = Seq("A-109", "G-101", "A-109-R1", "A-103", "G-107")
            .Map(static (text, index) => (index, StandardName.From(NamingStandard.Uds, text).ThrowIfFail()));

        Seq<(int Sheet, StandardName Number)> numbered = StandardName.Renumber(pages, []).ThrowIfFail();

        Assert.Equal([(0, "A-103"), (1, "G-101"), (2, "A-103-R1"), (3, "A-104"), (4, "G-102")], numbered.Map(static page => (page.Sheet, page.Number.Text)));
    }

    [Fact]
    public void EveryCollisionWithAnUntouchedSheetPointsToThePageThatWouldOverwriteIt() {
        Seq<(int Sheet, StandardName Number)> pages = Seq("A-107", "A-108", "A-102")
            .Map(static (text, index) => (index, StandardName.From(NamingStandard.Uds, text).ThrowIfFail()));
        Seq<StandardName> reserved = Seq("A-104", "A-103").Map(static text => StandardName.From(NamingStandard.Uds, text).ThrowIfFail());

        Seq<DraftingReason.NumberTaken> conflicts = StandardName.Renumber(pages, reserved).RequireFailure().Failures<DraftingReason.NumberTaken>();

        Assert.Equal([(1, "A-103"), (2, "A-104")], conflicts.Map(static fault => (fault.Index, fault.Number.Text)));
    }
}
