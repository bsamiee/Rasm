using Rasm.Testing;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NamingTests {

    // --- [STANDARDS_VALIDATION]

    [Fact]
    public void DisciplineTableHoldsTwentyOneUdsCodesInStandardOrder() {
        Assert.Equal(21, Discipline.Items.Count);
        Assert.Equal("G", Discipline.Items[0].Key);
        Assert.Equal("A", Discipline.Architectural.Key);
        Assert.Equal("O", Discipline.Items[^1].Key);
    }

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

    public static TheoryData<string, string> ValidRoundTripCases { get; } = new() {
        { "UDS", "A-101" },
        { "UDS", "AD101" },
        { "UDS", "A-101-R1" },
        { "ISO 19650", "PRJ1-ORG-ZZ-01-DR-A-0001" },
        { "NCS", "A-WALL" },
        { "NCS", "A-WALL-FULL-EXTR-N" },
        { "ISO 13567", "A-WALL01E-" },
        { "ISO 13567", "A-WALL01E-NSEC1" },
        { "AEC (UK)", "A-EF_25_10-M-WallPlan" },
        { "AEC (UK)", "A-EF_25_10-M-WallPlan-Pln" },
    };

    [Theory]
    [MemberData(nameof(ValidRoundTripCases))]
    public void FromRoundTripsExactlyAcrossAllFiveStandards(string standardName, string text) {
        NamingStandard standard = Resolve(standardName);
        StandardName parsed = StandardName.From(standard, text).ThrowIfFail();
        Assert.Equal(text, parsed.Text);
        Assert.Equal(parsed, StandardName.From(standard, parsed.Text).ThrowIfFail());
    }

    [Theory]
    [InlineData("UDS", "A-101-")]
    [InlineData("UDS", "A-101--")]
    [InlineData("UDS", "1-101")]
    [InlineData("ISO 13567", "A-WALL01E--")]
    [InlineData("ISO 13567", "A-WALL01E-----")]
    [InlineData("NCS", "A-WALL-")]
    [InlineData("ISO 19650", "PRJ-ORG-ZZ-01-DR-A")]
    public void FromRejectsMalformedAndTrailingPadNames(string standardName, string invalidText) =>
        Expect.FailedReason(StandardName.From(Resolve(standardName), invalidText), DraftingReason.NameBroken);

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

    // --- [LOOKUP]

    private static NamingStandard Resolve(string name) =>
        name switch {
            "UDS" => NamingStandard.Uds,
            "ISO 19650" => NamingStandard.Iso19650,
            "NCS" => NamingStandard.Ncs,
            "ISO 13567" => NamingStandard.Iso13567,
            _ => NamingStandard.AecUk,
        };
}
