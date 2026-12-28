using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextEditorStateTests {
    [Theory]
    [InlineData("می\u200C", "می")]
    [InlineData("۳\u200C", "۳")]
    [InlineData("مُ", "م")]
    [InlineData("שׁ", "ש")]
    [InlineData("e\u0301", "")]
    [InlineData("👩\u200D🚀", "")]
    [InlineData("葛\U000E0100", "")]
    public void BackspaceUndoesOneKeystrokeOfAJoinedScriptAndAWholeSymbolElsewhere(string text, string expected)
        => Assert.Equal(expected, new TextEditorState(new TextSelection(text)).Delete(forward: false).Selection.Text);
}
