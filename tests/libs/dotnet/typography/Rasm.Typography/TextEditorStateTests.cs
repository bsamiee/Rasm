using System.Globalization;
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
        => Assert.Equal(expected, new TextEditorState(new TextSelection(text)).Delete(CaretDirection.Backward).Selection.Text);

    [Fact]
    public void AWordComposedOverASelectionIsOneStepOfTheHistory() {
        TextSelection written = new("🌙old!", 5, 2);

        TextEditorState committed = new TextEditorState(written).Compose(new("ni", 1, 1)).Compose(new("nihon", 3, 3)).Commit("日本");

        Assert.Equal("🌙日本!", committed.Selection.Text);
        Assert.Equal(Some("🌙日本".Length), committed.Selection.Caret);
        Assert.False(committed.IsComposing);
        Assert.Equal(written, committed.Undo().Selection);
        Assert.Equal(committed.Selection, committed.Undo().Redo().Selection);
    }

    [Fact]
    public void ACompositionEmptiedByItsInputMethodLeavesNoMarkAndReturnsTheTextItReplaced() {
        TextSelection written = new("a🌙b", 3, 1);

        TextEditorState emptied = new TextEditorState(written).Compose(new("新", 1, 1)).Compose(new("", int.MaxValue, int.MaxValue));

        Assert.Equal("ab", emptied.Selection.Text);
        Assert.Equal(Some(1), emptied.Selection.Caret);
        Assert.True(emptied.Selection.Marked.IsNone);
        Assert.Equal(written, emptied.Undo().Selection);
    }

    [Fact]
    public void AMoveToTheRightGoesRightAcrossAChangeOfDirection() {
        using FontCollection fonts = new();
        const string Words = "Tower برج میلاد Tehran";
        TextLayout layout = fonts.Layout([Words], new TextStyle { Size = 13f }, CultureInfo.InvariantCulture);

        TextEditorState selected = new TextEditorState(new TextSelection(Words, 2, 8)).Move(CaretDirection.Right, layout: layout);
        float[] stops = [.. Enumerable.Range(1, 4).Aggregate(Seq(new TextEditorState(new TextSelection(Words, 0, 0))),
            (moved, _) => moved.Add(moved[^1].Move(CaretDirection.Right, TextGranularity.Word, layout: layout))).Map(Across)];

        Assert.Equal(Some(8), selected.Selection.Caret);
        Assert.All(stops.Zip(stops.Skip(1)), static pair => Assert.True(pair.Second > pair.First));
        Assert.Equal(layout.Size.Width, stops[^1], 0.05f);

        float Across(TextEditorState state) => layout.Caret(state.Selection.Focus, state.Selection.Affinity).Primary.Left;
    }

    [Fact]
    public void AMoveByParagraphStopsAtItsEndsAndThenAtThoseOfTheNext() {
        TextEditorState start = new(new TextSelection("one\ntwo\nsix", 5, 5));

        TextEditorState up = start.Move(CaretDirection.Up, TextGranularity.Paragraph);
        TextEditorState down = start.Move(CaretDirection.Down, TextGranularity.Paragraph);

        Assert.Equal((4, 0), (up.Selection.Focus, up.Move(CaretDirection.Up, TextGranularity.Paragraph).Selection.Focus));
        Assert.Equal((7, 11), (down.Selection.Focus, down.Move(CaretDirection.Down, TextGranularity.Paragraph).Selection.Focus));
    }
}
