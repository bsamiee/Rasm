using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextSelectionTests {
    [Fact]
    public void CommittingARevisedCompositionReplacesOnlyTheMarkedTextOfABackwardSelection() {
        TextSelection original = new("🌙old!", 5, 2);

        TextSelection committed = original.Composed("ni", 1).Composed("nihon", 3).Inserted("日本");

        Assert.Equal("🌙日本!", committed.Text);
        Assert.Equal(Some("🌙日本".Length), committed.Caret);
        Assert.True(committed.Marked.IsNone);
    }

    [Fact]
    public void AnEmptyCompositionClearsItsMarksAndClampsTheCaretAtTheInsertionPoint() {
        TextSelection selected = new("a🌙b", 3, 1);

        TextSelection cleared = selected.Composed("新", 1).Composed("", int.MaxValue);

        Assert.Equal("ab", cleared.Text);
        Assert.Equal(Some(1), cleared.Caret);
        Assert.True(cleared.Marked.IsNone);
    }
}
