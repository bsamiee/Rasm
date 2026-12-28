using CsCheck;
using NodaTime;
using Rasm.Drafting.Sheets;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests.Sheets;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TitleBlocksTests {

    // --- [REVISIONS]

    [Fact]
    public void RevisionLettersCarryPastTheLastPermittedLetterWithoutReusingAnEarlierIssue()
        => Assert.All(Seq<(RevisionScheme Scheme, string Letters)>(
            (RevisionScheme.AsmeY14, "abcdefghjklmnprtuvwy"), (RevisionScheme.Iso7200, "abcdefghjklmnpqrstuvwxyz")), static row =>
                Gen.Int[0, row.Letters.Length - 2].Sample(index => {
                    RevisionIndex issue = RevisionIndex.Read(row.Scheme, $"{row.Letters[index]}{row.Letters[^1]}").ThrowIfFail();

                    Assert.Equal((index + 2) * row.Letters.Length, issue.Ordinal);
                    Assert.Equal($"{char.ToUpperInvariant(row.Letters[index + 1])}A", issue.Next().ThrowIfFail().ToString());
                }));

    [Fact]
    public void AsmeRevisionsEndAtTwoLetters()
        => _ = Expect.FailedReason(RevisionIndex.Read(RevisionScheme.AsmeY14, "YY").ThrowIfFail().Next(), DraftingReason.Range);

    [Fact]
    public void RevisionIndicesSupportOrderingSteppingAndBoundaryGuards() {
        RevisionIndex first = RevisionIndex.Validated(RevisionScheme.Iso7200, 1).ThrowIfFail();
        RevisionIndex third = first.Advance(2).ThrowIfFail();

        Assert.Equal(("A", "C"), (first.ToString(), third.ToString()));
        Assert.True(first < third);
        Assert.Equal(first, third.Advance(-2).ThrowIfFail());
        Assert.Equal(Some(0), Expect.FailedReason(first.Previous(), DraftingReason.Range).SubjectAs<int>());
        Assert.Equal(Some(int.MaxValue), Expect.FailedReason(third.Advance(int.MaxValue), DraftingReason.Range).SubjectAs<int>());
    }

    [Fact]
    public void APreliminaryRevisionIsDraftedSharedAndThenPublished() {
        RevisionIndex draft = RevisionIndex.Read(RevisionScheme.Preliminary, "P01.02").ThrowIfFail();
        RevisionIndex shared = draft.Next().ThrowIfFail();

        Assert.Equal("P01.03", draft.NextDraft().ThrowIfFail().ToString());
        Assert.Equal("P01", shared.ToString());
        Assert.Equal("P02.01", shared.NextDraft().ThrowIfFail().ToString());
        Assert.Equal("C01", shared.NextStage().ThrowIfFail().ToString());
        Assert.True(draft < shared);
        Assert.True(shared < shared.NextStage().ThrowIfFail());
    }

    // --- [ISSUES]

    [Fact]
    public void ARejectedIssueIdentifiesEveryMissingOrInvalidField() {
        TitleField title = TitleField.Title;
        TitleField date = TitleField.DateOfIssue;
        TitleField revision = TitleField.RevisionIndex;

        Error refused = TitleBlock.Validated([title, date, revision], RevisionScheme.AsmeY14, HashMap((title, "  "), (date, "2100-02-29"), (revision, "Q"))).RequireFailure();

        Assert.Equal(Some(title.Name), refused.FindFault(DraftingReason.Missing).Bind(static fault => fault.SubjectAs<string>()));
        Assert.Equal(["2100-02-29", "Q"], refused.Faults<DraftingReason>().Filter(static fault => fault.HasReason(DraftingReason.Unreadable) && fault.Inner.IsNone)
            .Choose(static fault => fault.SubjectAs<string>()));
    }

    [Fact]
    public void AnUndeclaredFieldCannotDisappearSilentlyFromAnIssue()
        => Assert.Equal(Some(TitleField.Checker.Name), Expect.FailedReason(TitleBlock.Validated([TitleField.DateOfIssue], RevisionScheme.Iso7200,
            HashMap<TitleField, string>((TitleField.DateOfIssue, "2000-02-29"), (TitleField.Checker, "JS"))), DraftingReason.Undeclared).SubjectAs<string>());

    [Fact]
    public void BlankOptionalEntriesAreOmittedWhenAnIssueIsDated() {
        TitleField date = TitleField.DateOfIssue;
        TitleField checker = TitleField.Checker;
        TitleBlock block = TitleBlock.Validated([date, checker], RevisionScheme.Iso7200, HashMap((date, " 2000-02-29 "), (checker, " "))).ThrowIfFail();

        Assert.Equal(HashMap((date, "2000-02-29")), block.Values);
    }

    [Fact]
    public void NextIssueAdvancesRevisionAndDateTogether() {
        TitleField date = TitleField.DateOfIssue;
        TitleField checker = TitleField.Checker;
        TitleBlock initial = TitleBlock.Validated([date, TitleField.RevisionIndex, checker], RevisionScheme.Iso7200, HashMap((date, "2026-01-15"), (checker, "AB"))).ThrowIfFail();
        TitleBlock first = initial.NextIssue(new LocalDate(2026, 2, 1)).ThrowIfFail();
        TitleBlock second = first.NextIssue(new LocalDate(2026, 3, 1)).ThrowIfFail();

        Assert.Equal((Some("A"), Some(new LocalDate(2026, 2, 1))), (first.Text(TitleField.RevisionIndex), first.IssueDate));
        Assert.Equal((Some("B"), Some(new LocalDate(2026, 3, 1)), Some("AB")), (second.Text(TitleField.RevisionIndex), second.IssueDate, second.Text(checker)));
    }
}
