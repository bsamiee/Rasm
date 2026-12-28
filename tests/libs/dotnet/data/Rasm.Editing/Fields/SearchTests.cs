using System.Globalization;
using Rasm.Editing.Fields;
using Xunit;

namespace Rasm.Editing.Tests.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SearchTests {
    private static readonly Item<int> s_joint = new("Bed joint") { Note = "Mortar", Terms = ["Pointing"], Section = "Brick" };

    public static TheoryData<string, bool> Queries
        => new() {
            { "brick joint", true },
            { "MORTÀR  bed", true },
            { "p*ting brick", true },
            { "brick slate", false },
            { "joint*bed", false },
            { " * ", true },
        };

    [Theory]
    [MemberData(nameof(Queries))]
    public void EveryWordStandsInSomeTextOfTheItem(string query, bool found)
        => Assert.Equal(found, Search.Of(query).Matches(s_joint, CultureInfo.InvariantCulture));

    [Fact]
    public void AHeadingAnswersItsWordsAndLeavesTheRestToWhatItHolds() {
        Search left = Search.Of("joint width").Unanswered(["Joint", "Gap between two bricks"], CultureInfo.InvariantCulture);

        Assert.Equal(["width"], left.Terms);
    }

    [Fact]
    public void APhraseKeptWholeMarksItsWordsOnlyTogether() {
        Search phrase = new(["bed joint"]);

        Assert.Equal<System.Range>([7..16], phrase.Ranges("joint, bed joint", CultureInfo.InvariantCulture));
    }
}
