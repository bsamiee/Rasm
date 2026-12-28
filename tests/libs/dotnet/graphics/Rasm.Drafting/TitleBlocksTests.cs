using Rasm.Drafting.Annotation;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using NodaTime;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TitleBlocksTests {

    // --- [REVISIONS]

    [Theory]
    [InlineData("Y", "AA")]
    [InlineData("AY", "BA")]
    [InlineData("H", "J")]
    [InlineData("R", "T")]
    [InlineData("W", "Y")]
    public void AsmeRevisionLettersSkipTheSixItOmitsAndCarryAfterY(string held, string next)
        => Assert.Equal(next, RevisionIndex.Read(RevisionScheme.AsmeY14, held).ThrowIfFail().Next().ThrowIfFail().ToString());

    [Fact]
    public void AsmeRevisionsEndAtTwoLetters()
        => _ = Expect.FailedReason(RevisionIndex.Read(RevisionScheme.AsmeY14, "YY").ThrowIfFail().Next(), DraftingReason.Range);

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

    [Theory]
    [InlineData("P1")]
    [InlineData("P00")]
    [InlineData("P01.1")]
    [InlineData("X01")]
    public void AMalformedPreliminaryRevisionIsRefused(string text) => Assert.True(RevisionIndex.Read(RevisionScheme.Preliminary, text).IsFail);

    // --- [ISSUES]

    [Fact]
    public void ARejectedIssueIdentifiesEveryMissingOrInvalidField() {
        TitleField title = TitleField.Iso7200.Title;
        TitleField date = TitleField.Iso7200.DateOfIssue;
        TitleField revision = TitleField.Iso7200.RevisionIndex;

        Error refused = TitleBlock.Validated([title, date, revision], RevisionScheme.AsmeY14, HashMap((title, "  "), (date, "2100-02-29"), (revision, "Q"))).RequireFailure();

        Assert.Equal(Some(title.Name), refused.FindFault(DraftingReason.Missing).Bind(static fault => fault.SubjectAs<string>()));
        Assert.Equal(["2100-02-29", "Q"], refused.Faults<DraftingReason>().Filter(static fault => fault.HasReason(DraftingReason.Unreadable) && fault.Inner.IsNone)
            .Choose(static fault => fault.SubjectAs<string>()));
    }

    [Fact]
    public void AnUndeclaredFieldCannotDisappearSilentlyFromAnIssue()
        => Assert.Equal(Some(TitleField.Custom.Checker.Name), Expect.FailedReason(TitleBlock.Validated([TitleField.Iso7200.DateOfIssue], RevisionScheme.Iso7200,
            HashMap<TitleField, string>((TitleField.Iso7200.DateOfIssue, "2000-02-29"), (TitleField.Custom.Checker, "JS"))), DraftingReason.Undeclared).SubjectAs<string>());

    [Fact]
    public void BlankOptionalEntriesAreOmittedWhenAnIssueIsDated() {
        TitleField date = TitleField.Iso7200.DateOfIssue;
        TitleField checker = TitleField.Custom.Checker;

        Assert.Equal(HashMap<TitleField, TitleValue>((date, new LocalDate(2000, 2, 29))),
            TitleBlock.Validated([date, checker], RevisionScheme.Iso7200, HashMap((date, " 2000-02-29 "), (checker, " "))).ThrowIfFail().Values);
    }

    [Fact]
    public void EachIssueAdvancesTheRevisionAndDateAndStaysInTheHistory() {
        TitleField date = TitleField.Iso7200.DateOfIssue;
        TitleField checker = TitleField.Custom.Checker;
        TitleBlock initial = TitleBlock.Validated([date, TitleField.Iso7200.RevisionIndex, checker], RevisionScheme.Iso7200,
            HashMap((date, "2026-01-15"), (checker, "AB"))).ThrowIfFail();
        TitleBlock second = initial.NextIssue(new LocalDate(2026, 2, 1), "Stair widened").Bind(static block => block.NextIssue(new LocalDate(2026, 3, 1))).ThrowIfFail();

        Assert.Equal((Some("B"), Some(new LocalDate(2026, 3, 1)), Some("AB")), (second.Text(TitleField.Iso7200.RevisionIndex), second.IssueDate, second.Text(checker)));
        Assert.Equal([("A", "Stair widened"), ("B", "")], second.History.Map(static revision => (revision.Index.ToString(), revision.Description)));
        _ = Expect.FailedReason(second.Issue(second.History[0]), DraftingReason.Order);
    }

    // --- [FORMS]

    [Fact]
    public void ThePublishedTitleBlocksFillTheirOutlineWithoutOverlap()
        => Assert.All(Seq(TitleBlockForm.Iso7200Compact, TitleBlockForm.Iso7200Extended, TitleBlockForm.AsmeSmall, TitleBlockForm.AsmeLarge), static form => {
            Assert.Equal(form.Width * form.Height, form.Cells.Fold(UnitsNet.Area.Zero, static (total, cell) => total + cell.Area.Width * cell.Area.Height));
            Assert.All(form.Cells, cell => Assert.Single(form.Cells, other => other.Area.Contains(cell.Area.Center.X, cell.Area.Center.Y)));
        });

    [Fact]
    public void TheRevisionTableHangsFromTheUpperRightCornerAndGrowsDownward() {
        Sheet sheet = new(SheetSize.Standard.AnsiD, SheetOrientation.Landscape);
        StyleMetrics style = new(SheetSize.Standard.AnsiD, DrawingScale.Full);
        Revision first = new(RevisionIndex.Read(RevisionScheme.AsmeY14, "A").ThrowIfFail(), new LocalDate(2026, 1, 15), "Bore enlarged", Zone: "B4");
        SheetMarks marks = sheet.RevisionTable([first], RevisionTableForm.AsmeY14(UnitsNet.Length.FromInches(4)).ThrowIfFail(), style);
        SheetBounds space = sheet.DrawingSpace;

        Assert.Equal(new SheetBounds(space.Right - UnitsNet.Length.FromInches(7.4m), space.Top - UnitsNet.Length.FromInches(0.25m), space.Right, space.Top).Outline, marks.Strokes[0].Points);
        Assert.Equal(space.Top - UnitsNet.Length.FromInches(0.75m), marks.Strokes[marks.Strokes.Count - 1].Points[0].Y);
        Assert.Equal(["REVISION HISTORY", "ZONE", "REV", "DESCRIPTION", "DATE", "APPROVED", "B4", "A", "Bore enlarged", "2026-01-15"], marks.Labels.Map(static label => label.Text));
    }
}
