using System.Globalization;
using CsCheck;
using Rasm.Drafting.Naming;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests.Naming;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NamingTests {

    // --- [FIELDS]

    [Fact]
    public void LayerAncestorsSkipAbsentMinorGroupsWithoutPromotingStatusToAMinorGroup() {
        StandardName layer = StandardName.From(NamingStandard.Ncs, "A-WALL-FULL-N").ThrowIfFail();

        Assert.Equal(["A-WALL", "A-WALL-FULL", "A-WALL-FULL-N"], layer.Path.Map(static parent => parent.Text));
    }

    [Theory]
    [InlineData("A-101-", "-")]
    [InlineData("A-101R1", "R1")]
    [InlineData("A-1O1", "O1")]
    [InlineData("1-101", "1")]
    public void AStraySeparatorOrMisplacedCharacterCannotBecomeASheetNumber(string text, string found) {
        Assert.True(StandardName.From(NamingStandard.Uds, text).IsFail);
        Assert.Equal([found], NamingStandard.Uds.Check(text).Map(static refusal => refusal.Found));
    }

    [Fact]
    public void ASecondSequenceWouldLeaveSheetRenumberingAmbiguous() {
        NameField floor = new("floor", "0123456789", MinWidth: 1, MaxWidth: 2) { FirstNumber = 0 };

        Assert.Equal(Some("floor, sheet"), Expect.FailedReason(NamingStandard.Validated("Tower", new NameLayout.Delimited('-'), [floor, floor with { Key = "sheet" }]),
            DraftingReason.Repeated).SubjectAs<string>());
    }

    [Fact]
    public void DelimitedParsingSkipsOptionalFieldsByCharacterSetNotWidthAlone() {
        NamingStandard standard = NamingStandard.Validated("Mixed", new NameLayout.Delimited('-'), [
            new("prefix", "ABCDEFGHIJKLMNOPQRSTUVWXYZ", MinWidth: 2, MaxWidth: 2),
            new("zone", "0123456789", MinWidth: 2, MaxWidth: 2, Required: false),
            new("phase", "ABCDEFGHIJKLMNOPQRSTUVWXYZ", MinWidth: 2, MaxWidth: 2, Required: false),
        ]).ThrowIfFail();
        StandardName parsed = StandardName.From(standard, "AB-CD").ThrowIfFail();

        Assert.Equal(Some("AB"), parsed.Find("prefix"));
        Assert.True(parsed.Find("zone").IsNone);
        Assert.Equal(Some("CD"), parsed.Find("phase"));
        Assert.Equal(Some(0), Expect.FailedReason(NamingStandard.Validated("EmptyAlphabet", new NameLayout.Delimited('-'), [new("code", "", MinWidth: 1, MaxWidth: 2)]), DraftingReason.Range).Index);
    }

    [Fact]
    public void ReplacingTheSequenceRetainsTheOtherFieldsAndValidatesWidth() {
        StandardName sheet = StandardName.From(NamingStandard.Uds, "A-109-R1").ThrowIfFail();
        StandardName iso = StandardName.From(NamingStandard.Iso19650, "PRJ-ORG-ZZ-01-DR-A-9").ThrowIfFail();

        Assert.Equal("A-103-R1", sheet.WithSequence(3).ThrowIfFail().Text);
        Assert.True(sheet.WithSequence(100).IsFail);
        Assert.Equal("PRJ-ORG-ZZ-01-DR-A-10", iso.WithSequence(10).ThrowIfFail().Text);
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

        Assert.Equal([(Some(1), Some("A-103")), (Some(2), Some("A-104"))], StandardName.Renumber(pages, reserved).RequireFailure().Faults<DraftingReason>()
            .Map(static fault => (fault.Index, fault.SubjectAs<StandardName>().Map(static number => number.Text))));
    }
}
