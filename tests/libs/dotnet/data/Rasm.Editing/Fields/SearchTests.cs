using System.Globalization;
using Rasm.Editing.Fields;
using Xunit;

namespace Rasm.Editing.Tests.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SearchTests {
    private static readonly Item<int> s_joint = new("Bed joint") { Note = "Mortar", Terms = ["Pointing"], Section = "Brick" };

    [Theory]
    [InlineData("brick joint", true)]
    [InlineData("brick slate", false)]
    public void EveryWordStandsInSomeTextOfTheItem(string query, bool found)
        => Assert.Equal(found, Search.Of(query).Matches(s_joint, CultureInfo.InvariantCulture));
}
