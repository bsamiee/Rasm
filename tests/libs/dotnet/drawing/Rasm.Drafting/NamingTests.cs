using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NamingTests {

    // --- [STANDARDS_VALIDATION]

    [Fact]
    public void NamingStandardValidatedRejectsInvalidDefinitions() {
        NameField seqA = new("seq1", FieldRole.Sequence, 1, Some(3), Required: true, "0123456789");
        NameField seqB = new("seq2", FieldRole.Sequence, 1, Some(3), Required: true, "0123456789");
        NameField badWidth = new("bad", FieldRole.Code, 3, Some(2), Required: true, "ABC");

        Expect.FailedReason(NamingStandard.Validated("  ", new NameLayout.Delimited('-'), [seqA]), DraftingReason.Blank);
        Expect.FailedReason(NamingStandard.Validated("Empty", new NameLayout.Delimited('-'), []), DraftingReason.Repeated);
        Expect.FailedReason(NamingStandard.Validated("Dup", new NameLayout.Delimited('-'), [seqA, seqA]), DraftingReason.Repeated);
        Expect.FailedReason(NamingStandard.Validated("TwoSeq", new NameLayout.Delimited('-'), [seqA, seqB]), DraftingReason.Repeated);
        Expect.FailedReason(NamingStandard.Validated("BadWidth", new NameLayout.Delimited('-'), [badWidth]), DraftingReason.NameBroken);
    }

    // --- [ROUNDTRIP_AND_PARSING]

    [Fact]
    public void FromRoundTripsExactlyAcrossAllFiveStandards()
        => Assert.All(Seq<(NamingStandard Standard, string Text)>(
            (NamingStandard.Uds, "A-101"),
            (NamingStandard.Uds, "AD101"),
            (NamingStandard.Uds, "A-101-R1"),
            (NamingStandard.Iso19650, "PRJ1-ORG-ZZ-01-DR-A-0001"),
            (NamingStandard.Ncs, "A-WALL"),
            (NamingStandard.Ncs, "A-WALL-FULL-EXTR-N"),
            (NamingStandard.Iso13567, "A-WALL01E-"),
            (NamingStandard.Iso13567, "A-WALL01E-NSEC1"),
            (NamingStandard.AecUk, "A-EF_25_10-M-WallPlan"),
            (NamingStandard.AecUk, "A-EF_25_10-M-WallPlan-Pln")),
            static row => Assert.Equal(row.Text, StandardName.From(row.Standard, row.Text).ThrowIfFail().Text));

    [Fact]
    public void FromRejectsMalformedAndTrailingPadNames()
        => Assert.All(Seq<(NamingStandard Standard, string Text)>(
            (NamingStandard.Uds, "A-101-"),
            (NamingStandard.Uds, "A-101--"),
            (NamingStandard.Uds, "1-101"),
            (NamingStandard.Iso13567, "A-WALL01E--"),
            (NamingStandard.Iso13567, "A-WALL01E-----"),
            (NamingStandard.Ncs, "A-WALL-"),
            (NamingStandard.Iso19650, "PRJ-ORG-ZZ-01-DR-A")),
            static row => Expect.FailedReason(StandardName.From(row.Standard, row.Text), DraftingReason.NameBroken));

    [Fact]
    public void PositionalNamesPreserveLaterFieldsAcrossPaddedOmissions() {
        NameField family = new("family", FieldRole.Code, 1, Some(3), Required: true, "ABC");
        NameField variant = new("variant", FieldRole.Code, 1, Some(3), Required: false, "ABC");
        NameField segment = new("segment", FieldRole.Code, 1, Some(2), Required: true, "ABC");
        NameField number = new("number", FieldRole.Sequence, 1, None, Required: true, "0123456789");
        NamingStandard standard = NamingStandard.Validated("Segments", new NameLayout.Positional('_'), [family, variant, segment, number]).ThrowIfFail();

        const string Text = "A_____BC01234";
        StandardName name = StandardName.From(standard, Text).ThrowIfFail();
        Assert.Equal(Text, name.Text);
        Assert.Equal(Some("BC"), name.Fields.Find(segment));
        Assert.True(name.Fields.Find(variant).IsNone);
        Expect.FailedReason(StandardName.From(standard, "A_____B"), DraftingReason.NameBroken);
    }

    // --- [PATH_RENUMBER_AND_POSITIONS]

    [Fact]
    public void PathEnumeratesRequiredPrefixThroughEachPresentOptionalField() {
        StandardName ncs = StandardName.From(NamingStandard.Ncs, "A-WALL-FULL-EXTR-N").ThrowIfFail();
        Assert.Equal(["A-WALL", "A-WALL-FULL", "A-WALL-FULL-EXTR", "A-WALL-FULL-EXTR-N"], ncs.Path.Map(static name => name.Text));
    }

    [Fact]
    public void RenumberClosesGapsPerSeriesPreservesPaddingAndDetectsCollisions() {
        StandardName a102 = StandardName.From(NamingStandard.Uds, "A-102").ThrowIfFail();
        StandardName a105 = StandardName.From(NamingStandard.Uds, "A-105").ThrowIfFail();
        StandardName m204 = StandardName.From(NamingStandard.Uds, "M-204").ThrowIfFail();
        StandardName m209 = StandardName.From(NamingStandard.Uds, "M-209").ThrowIfFail();

        Seq<(string Sheet, StandardName Number)> renumbered = StandardName.Renumber(
            [("s1", a102), ("s2", a105), ("s3", m204), ("s4", m209)],
            []).ThrowIfFail();
        Assert.Equal(["A-102", "A-103", "M-204", "M-205"], renumbered.Map(static entry => entry.Number.Text));

        StandardName a103 = StandardName.From(NamingStandard.Uds, "A-103").ThrowIfFail();
        Fault<DraftingReason> collision = Expect.FailedReason(
            StandardName.Renumber([("s1", a102), ("s2", a105)], [a103]),
            DraftingReason.NumberTaken);
        Assert.Equal(Some(1), collision.Index);

        Seq<(string Sheet, int Ordinal, int Count)> positions = StandardName.Positions([("late", a105), ("early", a102), ("mech", m204)]);
        Assert.Equal([("early", 1, 2), ("late", 2, 2), ("mech", 1, 1)], positions);
    }

    // --- [ORDERING]

    [Fact]
    public void CompareToRespectsUdsDisciplineRankNumericSequenceAndCustomStandardCollisions() {
        StandardName general = StandardName.From(NamingStandard.Uds, "G-101").ThrowIfFail();
        StandardName arch = StandardName.From(NamingStandard.Uds, "A-101").ThrowIfFail();
        StandardName mech = StandardName.From(NamingStandard.Uds, "M-101").ThrowIfFail();
        StandardName iso2 = StandardName.From(NamingStandard.Iso19650, "P-O-Z-1-D-A-2").ThrowIfFail();
        StandardName iso10 = StandardName.From(NamingStandard.Iso19650, "P-O-Z-1-D-A-10").ThrowIfFail();

        Assert.True(general < arch);
        Assert.True(arch < mech);
        Assert.True(iso2 < iso10);
        Assert.True(general.CompareTo(other: null) > 0);

        NamingStandard customA = NamingStandard.Validated("SHARED", new NameLayout.Delimited('-'), [
            new("alpha", FieldRole.Code, 1, Some(4), Required: true, "ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
        ]).ThrowIfFail();
        NamingStandard customB = NamingStandard.Validated("SHARED", new NameLayout.Delimited('-'), [
            new("beta", FieldRole.Code, 1, Some(4), Required: true, "ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
        ]).ThrowIfFail();

        StandardName left = StandardName.From(customA, "ONE").ThrowIfFail();
        StandardName right = StandardName.From(customB, "TWO").ThrowIfFail();
        int lr = left.CompareTo(right);
        int rl = right.CompareTo(left);
        Assert.NotEqual(0, lr);
        Assert.Equal(-Math.Sign(lr), Math.Sign(rl));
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
            Assert.True(a.CompareTo(b) > 0 || b.CompareTo(c) > 0 || a.CompareTo(c) <= 0);
            Assert.True(a.CompareTo(b) >= 0 || b.CompareTo(c) > 0 || a.CompareTo(c) < 0);
        });
    }
}
