using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TitleBlocksTests {

    // --- [REVISION_ALPHABET_AND_INDEX]

    [Fact]
    public void RevisionAlphabetsHoldDocumentedCountsAndBoundaryMappings() {
        Assert.Equal(20, RevisionAlphabet.Asme.Symbols.Length);
        Assert.Equal(8_420, RevisionAlphabet.Asme.Count);
        Assert.Equal(24, RevisionAlphabet.Iso.Symbols.Length);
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

    [Theory]
    [InlineData(true, "")]
    [InlineData(true, "AAAA")]
    [InlineData(true, "I")]
    [InlineData(true, "O")]
    [InlineData(true, "A1")]
    [InlineData(false, "Q")]
    [InlineData(false, "S")]
    [InlineData(false, "X")]
    [InlineData(false, "Z")]
    public void RevisionIndexFromLettersRejectsExcludedLettersAndInvalidLengths(bool isIso, string letters) {
        RevisionAlphabet alphabet = isIso ? RevisionAlphabet.Iso : RevisionAlphabet.Asme;
        Expect.FailedReason(RevisionIndex.FromLetters(alphabet, letters), DraftingReason.RevisionLetters);
    }

    [Fact]
    public void RevisionIndexNormalizesLowercaseLetters() {
        RevisionIndex parsed = RevisionIndex.FromLetters(RevisionAlphabet.Iso, "ab").ThrowIfFail();
        Assert.Equal("AB", parsed.ToString());
        Assert.Equal(26, parsed.Ordinal);
    }

    // --- [PROPERTIES]

    [Fact]
    public void RevisionIndexFormsBijectionBetweenOrdinalsAndLettersAcrossBothAlphabets() {
        Gen.Int[1, RevisionAlphabet.Iso.Count].Sample(static ordinal => {
            RevisionIndex index = RevisionIndex.Validated(RevisionAlphabet.Iso, ordinal).ThrowIfFail();
            Assert.Equal(index, RevisionIndex.FromLetters(RevisionAlphabet.Iso, index.ToString()).ThrowIfFail());
            if (ordinal < RevisionAlphabet.Iso.Count)
                Assert.Equal(ordinal + 1, index.Next().ThrowIfFail().Ordinal);
        });

        Gen.Int[1, RevisionAlphabet.Asme.Count].Sample(static ordinal => {
            RevisionIndex index = RevisionIndex.Validated(RevisionAlphabet.Asme, ordinal).ThrowIfFail();
            Assert.Equal(index, RevisionIndex.FromLetters(RevisionAlphabet.Asme, index.ToString()).ThrowIfFail());
            if (ordinal < RevisionAlphabet.Asme.Count)
                Assert.Equal(ordinal + 1, index.Next().ThrowIfFail().Ordinal);
        });
    }

    [Fact]
    public void StandardNameCompareToSatisfiesStrictWeakOrderingAxioms() {
        Gen<StandardName> udsGen =
            Gen.Int[0, Discipline.Items.Count - 1].Select(Gen.Int[0, 9], Gen.Int[0, 99], Gen.Bool, static (disc, sheetType, seq, hasSuffix) => {
                string code = Discipline.Items[disc].Key;
                string suffix = hasSuffix ? "-A1" : "";
                string text = string.Create(CultureInfo.InvariantCulture, $"{code}-{sheetType}{seq:00}{suffix}");
                return StandardName.From(NamingStandard.Uds, text).ThrowIfFail();
            });

        udsGen.Select(udsGen, udsGen).Sample(static (a, b, c) => {
            Assert.Equal(0, a.CompareTo(a));
            Assert.Equal(-Math.Sign(a.CompareTo(b)), Math.Sign(b.CompareTo(a)));
            if (a.CompareTo(b) <= 0 && b.CompareTo(c) <= 0)
                Assert.True(a.CompareTo(c) <= 0);
            if (a.CompareTo(b) < 0 && b.CompareTo(c) <= 0)
                Assert.True(a.CompareTo(c) < 0);
        });
    }

    // --- [TITLE_BLOCK_VALIDATION]

    [Fact]
    public void TitleFieldCustomValidatesBlankAndIso7200Collisions() {
        Assert.Equal(19, TitleField.Iso7200.Items.Count);
        Expect.FailedReason(TitleField.Custom.Validated("  ", mandatory: false, TitleFormat.Text), DraftingReason.Blank);
        Expect.FailedReason(TitleField.Custom.Validated("Title", mandatory: false, TitleFormat.Text), DraftingReason.Repeated);

        TitleField.Custom custom = TitleField.Custom.Validated("  Contract  ", mandatory: true, TitleFormat.Text).ThrowIfFail();
        Assert.Equal("Contract", custom.Name);
        Assert.True(custom.Mandatory);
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
        Assert.True(badDate.Inner.IsSome);

        Expect.FailedReason(
            TitleBlock.Validated(schema, RevisionAlphabet.Iso, validEntries.Add(TitleField.Custom.Client, "Acme")),
            DraftingReason.TitleUnknown);

        Expect.FailedReason(
            TitleBlock.Validated([TitleField.Iso7200.Title, TitleField.Iso7200.Title], RevisionAlphabet.Iso, HashMap<TitleField, string>((TitleField.Iso7200.Title, "Plan"))),
            DraftingReason.Repeated);
    }
}
