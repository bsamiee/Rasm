using Rasm.Drafting.Issues;
using CsCheck;
using NodaTime;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TitleBlocksTests {

    // --- [REVISIONS]

    [Fact]
    public void RevisionLettersCarryPastTheLastPermittedLetterWithoutReusingAnEarlierIssue()
        => Assert.All(Seq<(RevisionAlphabet Alphabet, string Letters)>(
            (RevisionAlphabet.Asme, "abcdefghjklmnprtuvwy"), (RevisionAlphabet.Iso, "abcdefghjklmnpqrstuvwxyz")), static row => {
                Gen.Int[0, row.Letters.Length - 2].Sample(index => {
                    string previous = $"{row.Letters[index]}{row.Letters[^1]}";
                    RevisionIndex issue = RevisionIndex.FromLetters(row.Alphabet, previous).ThrowIfFail();

                    Assert.Equal((index + 2) * row.Letters.Length, issue.Ordinal);
                    Assert.Equal($"{char.ToUpperInvariant(row.Letters[index + 1])}A", issue.Next().ThrowIfFail().ToString());
                });
            });

    [Fact]
    public void AFullThreeLetterRevisionCannotWrapBackToTheFirstIssue()
        => Assert.Equal(20 + 20 * 20 + 20 * 20 * 20 + 1, RevisionIndex.FromLetters(RevisionAlphabet.Asme, "YYY").ThrowIfFail().Next()
            .RequireFailure().Single<DraftingReason.RevisionOrdinal>().Ordinal);

    [Fact]
    public void RevisionIndicesSupportOrderingSteppingAndBoundaryGuards() {
        RevisionIndex first = RevisionIndex.First(RevisionAlphabet.Iso).ThrowIfFail();
        RevisionIndex third = first.Advance(2).ThrowIfFail();

        Assert.Equal("A", first.ToString());
        Assert.Equal("C", third.ToString());
        Assert.True(first < third);
        Assert.Equal(first, third.Advance(-2).ThrowIfFail());
        Assert.Equal(0, first.Previous().RequireFailure().Single<DraftingReason.RevisionOrdinal>().Ordinal);
        Assert.Equal(int.MaxValue, third.Advance(int.MaxValue).RequireFailure().Single<DraftingReason.RevisionOrdinal>().Ordinal);
    }

    // --- [ISSUES]

    [Fact]
    public void ARejectedIssueIdentifiesEveryMissingOrInvalidFieldAndItsCause() {
        TitleField title = TitleField.Iso7200.Title;
        TitleField date = TitleField.Iso7200.DateOfIssue;
        TitleField revision = TitleField.Iso7200.RevisionIndex;
        HashMap<TitleField, string> entries = HashMap((title, "  "), (date, "2100-02-29"), (revision, "Q"));

        Seq<DraftingReason> faults = TitleBlock.Validated([title, date, revision], RevisionAlphabet.Asme, entries).RequireFailure().Failures<DraftingReason>();

        Assert.Collection(faults,
            missing => Assert.Equal(title, Assert.IsType<DraftingReason.TitleMissing>(missing).Field),
            invalid => {
                Assert.Equal(date, Assert.IsType<DraftingReason.TitleInvalid>(invalid).Field);
                Assert.Equal("2100-02-29", invalid.Inner.IfNone(Errors.None).Single<DraftingReason.IssueDate>().Text);
            },
            invalid => {
                Assert.Equal(revision, Assert.IsType<DraftingReason.TitleInvalid>(invalid).Field);
                Assert.Equal("Q", invalid.Inner.IfNone(Errors.None).Single<DraftingReason.RevisionLetters>().Letters);
            });
    }

    [Fact]
    public void AnUndeclaredFieldCannotDisappearSilentlyFromAnIssue()
        => Assert.Equal(
            [TitleField.Custom.Checker], TitleBlock.Validated([TitleField.Iso7200.DateOfIssue], RevisionAlphabet.Iso,
                HashMap<TitleField, string>((TitleField.Iso7200.DateOfIssue, "2000-02-29"), (TitleField.Custom.Checker, "JS")))
                .RequireFailure().Single<DraftingReason.TitleUnknown>().Fields);

    [Fact]
    public void BlankOptionalEntriesAreOmittedWhenAnIssueIsDated() {
        TitleField date = TitleField.Iso7200.DateOfIssue;
        TitleField checker = TitleField.Custom.Checker;
        TitleBlock block = TitleBlock.Validated([date, checker], RevisionAlphabet.Iso, HashMap((date, " 2000-02-29 "), (checker, " "))).ThrowIfFail();

        Assert.Equal(HashMap<TitleField, TitleValue>((date, new LocalDate(2000, 2, 29))), block.Values);
    }

    [Fact]
    public void NextIssueAdvancesRevisionAndDateTogether() {
        TitleField date = TitleField.Iso7200.DateOfIssue;
        TitleField checker = TitleField.Custom.Checker;
        TitleBlock initial = TitleBlock.Validated([date, TitleField.Iso7200.RevisionIndex, checker], RevisionAlphabet.Iso,
            HashMap((date, "2026-01-15"), (checker, "AB"))).ThrowIfFail();
        TitleBlock revA = initial.NextIssue(new LocalDate(2026, 2, 1)).ThrowIfFail();
        TitleBlock revB = revA.NextIssue(new LocalDate(2026, 3, 1)).ThrowIfFail();

        Assert.Equal(Some("A"), revA.Text(TitleField.Iso7200.RevisionIndex));
        Assert.Equal(Some("B"), revB.Text(TitleField.Iso7200.RevisionIndex));
        Assert.Equal(Some(new LocalDate(2026, 3, 1)), revB.IssueDate);
        Assert.Equal(Some("AB"), revB.Text(checker));
    }
}
