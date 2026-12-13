using CsCheck;
using NodaTime;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TitleBlocksTests {

    // --- [REVISION_ALPHABET_AND_INDEX]

    [Fact]
    public void RevisionAlphabetsHoldDocumentedCountsAndBoundaryMappings() {
        Assert.Equal(8_420, RevisionAlphabet.Asme.Count);
        Assert.Equal(14_424, RevisionAlphabet.Iso.Count);

        Assert.Equal("A", RevisionIndex.Validated(RevisionAlphabet.Iso, 1).ThrowIfFail().ToString());
        Assert.Equal("Z", RevisionIndex.Validated(RevisionAlphabet.Iso, 24).ThrowIfFail().ToString());
        Assert.Equal("AA", RevisionIndex.Validated(RevisionAlphabet.Iso, 25).ThrowIfFail().ToString());
        Assert.Equal("ZZ", RevisionIndex.Validated(RevisionAlphabet.Iso, 600).ThrowIfFail().ToString());
        Assert.Equal("AAA", RevisionIndex.Validated(RevisionAlphabet.Iso, 601).ThrowIfFail().ToString());
        Assert.Equal("ZZZ", RevisionIndex.Validated(RevisionAlphabet.Iso, 14_424).ThrowIfFail().ToString());

        Assert.Equal("Y", RevisionIndex.Validated(RevisionAlphabet.Asme, 20).ThrowIfFail().ToString());
        Assert.Equal("AA", RevisionIndex.Validated(RevisionAlphabet.Asme, 21).ThrowIfFail().ToString());
        Assert.Equal("YYY", RevisionIndex.Validated(RevisionAlphabet.Asme, 8_420).ThrowIfFail().ToString());

        Expect.FailedReason(RevisionIndex.Validated(RevisionAlphabet.Iso, 0), DraftingReason.RevisionOrdinal);
        Expect.FailedReason(RevisionIndex.Validated(RevisionAlphabet.Iso, 14_425), DraftingReason.RevisionOrdinal);
        Expect.FailedReason(RevisionIndex.Validated(RevisionAlphabet.Iso, 14_424).ThrowIfFail().Next(), DraftingReason.RevisionOrdinal);
        Expect.FailedReason(RevisionIndex.Validated(RevisionAlphabet.Asme, 8_420).ThrowIfFail().Next(), DraftingReason.RevisionOrdinal);
    }

    [Fact]
    public void RevisionIndexFromLettersRejectsExcludedLettersAndInvalidLengths()
        => Assert.All(Seq<(RevisionAlphabet Alphabet, string Letters)>(
            (RevisionAlphabet.Iso, ""),
            (RevisionAlphabet.Iso, "AAAA"),
            (RevisionAlphabet.Iso, "I"),
            (RevisionAlphabet.Iso, "O"),
            (RevisionAlphabet.Iso, "A1"),
            (RevisionAlphabet.Asme, "Q"),
            (RevisionAlphabet.Asme, "S"),
            (RevisionAlphabet.Asme, "X"),
            (RevisionAlphabet.Asme, "Z")),
            static row => Expect.FailedReason(RevisionIndex.FromLetters(row.Alphabet, row.Letters), DraftingReason.RevisionLetters));

    [Fact]
    public void RevisionIndexNormalizesLowercaseLetters() {
        RevisionIndex parsed = RevisionIndex.FromLetters(RevisionAlphabet.Iso, "ab").ThrowIfFail();
        Assert.Equal("AB", parsed.ToString());
        Assert.Equal(26, parsed.Ordinal);
    }

    // --- [PROPERTIES]

    [Fact]
    public void RevisionIndexFormsBijectionBetweenOrdinalsAndLettersAcrossBothAlphabets()
        => Assert.All(Seq(RevisionAlphabet.Iso, RevisionAlphabet.Asme), static alphabet =>
            Gen.Int[1, alphabet.Count - 1].Sample(ordinal => {
                RevisionIndex index = RevisionIndex.Validated(alphabet, ordinal).ThrowIfFail();
                Assert.Equal(index, RevisionIndex.FromLetters(alphabet, index.ToString()).ThrowIfFail());
                Assert.Equal(ordinal + 1, index.Next().ThrowIfFail().Ordinal);
            }));

    // --- [TITLE_BLOCK_VALIDATION]

    [Fact]
    public void TitleFieldCustomValidatesBlankAndIso7200Collisions() {
        Expect.FailedReason(TitleField.Custom.Validated("  ", mandatory: false, TitleFormat.Text), DraftingReason.Blank);
        Expect.FailedReason(TitleField.Custom.Validated("Title", mandatory: false, TitleFormat.Text), DraftingReason.Repeated);

        TitleField.Custom custom = TitleField.Custom.Validated("  Contract  ", mandatory: true, TitleFormat.Text).ThrowIfFail();
        Assert.Equal("Contract", custom.Name);
        Expect.FailedReason(TitleBlock.Validated([custom], RevisionAlphabet.Iso, HashMap<TitleField, string>()), DraftingReason.TitleMissing);
    }

    [Fact]
    public void TitleBlockValidatesEntriesAndRejectsMissingInvalidUnknownAndDuplicateFields() {
        Seq<TitleField> schema = [TitleField.Iso7200.Title, TitleField.Iso7200.DateOfIssue, TitleField.Iso7200.RevisionIndex];
        HashMap<TitleField, string> validEntries = HashMap<TitleField, string>(
            (TitleField.Iso7200.Title, "  Ground Floor Plan  "),
            (TitleField.Iso7200.DateOfIssue, "2026-04-15"),
            (TitleField.Iso7200.RevisionIndex, "b"));

        TitleBlock block = TitleBlock.Validated(schema, RevisionAlphabet.Iso, validEntries).ThrowIfFail();
        Assert.Equal(Some((TitleValue)new TitleValue.Text("Ground Floor Plan")), block.Values.Find(TitleField.Iso7200.Title));
        Assert.Equal(Some((TitleValue)new TitleValue.Date(new LocalDate(2026, 4, 15))), block.Values.Find(TitleField.Iso7200.DateOfIssue));
        Assert.Equal(Some((TitleValue)new TitleValue.Revision(RevisionIndex.FromLetters(RevisionAlphabet.Iso, "B").ThrowIfFail())), block.Values.Find(TitleField.Iso7200.RevisionIndex));

        Expect.FailedReason(
            TitleBlock.Validated(schema, RevisionAlphabet.Iso, HashMap<TitleField, string>((TitleField.Iso7200.Title, "   "), (TitleField.Iso7200.DateOfIssue, "2026-04-15"))),
            DraftingReason.TitleMissing);

        Fault<DraftingReason> badDate = Expect.FailedReason(
            TitleBlock.Validated(schema, RevisionAlphabet.Iso, HashMap<TitleField, string>((TitleField.Iso7200.Title, "Plan"), (TitleField.Iso7200.DateOfIssue, "04/15/2026"))),
            DraftingReason.TitleInvalid);
        Assert.Equal(DraftingReason.IssueDate, Assert.IsType<Fault<DraftingReason>>(badDate.Inner.IfNone(static () => throw new InvalidOperationException())).Reason);

        Expect.FailedReason(
            TitleBlock.Validated(schema, RevisionAlphabet.Iso, validEntries.Add(TitleField.Custom.Client, "Acme")),
            DraftingReason.TitleUnknown);

        Expect.FailedReason(
            TitleBlock.Validated([TitleField.Iso7200.Title, TitleField.Iso7200.Title], RevisionAlphabet.Iso, HashMap<TitleField, string>((TitleField.Iso7200.Title, "Plan"))),
            DraftingReason.Repeated);
    }
}
