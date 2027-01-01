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

    [Theory]
    [InlineData("one\r\ntwo", 3, CaretDirection.Forward, 8)]
    [InlineData("one\r\ntwo", 5, CaretDirection.Backward, 0)]
    [InlineData("one\r\n\r\ntwo", 3, CaretDirection.Forward, 5)]
    [InlineData("one\r\n\r\ntwo", 7, CaretDirection.Backward, 5)]
    public void AParagraphMoveCrossesOneWholeBreakEvenAtAnEmptyParagraph(string text, int caret, CaretDirection direction, int edge) {
        TextEditorState editor = new(new TextSelection(text, caret, caret)) { Multiline = true };

        Assert.Equal(Some(edge), editor.Move(direction, TextGranularity.Paragraph).Selection.Caret);
        TextSelection extended = editor.Move(direction, TextGranularity.Paragraph, extend: true).Selection;
        Assert.Equal((caret, edge), (extended.Anchor, extended.Focus));
    }

    [Fact]
    public void TypingAfterTheHostMovesTheCaretStartsANewUndoStep() {
        TextEditorState typed = new TextEditorState(new TextSelection("ab")).Commit("c");
        TextSelection shifted = new("abc", 0, 0);
        TextEditorState synced = typed.Synced(shifted);
        TextEditorState updated = synced.Commit("x").Commit("y");

        Assert.True(synced.Revision > typed.Revision);
        Assert.Equal(new TextSelection("xyabc", 2, 2), updated.Selection);
        TextEditorState undone = updated.Undo();
        Assert.Equal(shifted, undone.Selection);
        Assert.Equal(new TextSelection("ab"), undone.Undo().Selection);
        Assert.Equal(updated.Selection, undone.Redo().Selection);
    }

    [Fact]
    public void EditsAfterAHostReplacementIgnoreBreaksFromThePreviousLayout() {
        using FontCatalog fonts = new();
        const string Previous = "a long description";
        TextLayout stale = fonts.Layout([Previous], new TextStyle { Size = 13f }, CultureInfo.InvariantCulture);
        TextSelection changed = new("e\u0301lan 👩🏽‍🚀", 0, 0);
        TextEditorState fresh = new TextEditorState(new TextSelection(Previous)).Commit("!").Synced(changed);

        Assert.False(fresh.CanUndo);
        Assert.False(fresh.IsModified);
        Assert.Equal(Some(2), fresh.Move(CaretDirection.Forward, layout: stale).Selection.Caret);
        Assert.Equal(Some(5), fresh.Move(CaretDirection.Forward, TextGranularity.Word, layout: stale).Selection.Caret);
        TextEditorState deleted = fresh.Select(changed.Length, changed.Length).Delete(CaretDirection.Backward, layout: stale);
        Assert.Equal(new TextSelection("e\u0301lan "), deleted.Selection);
        Assert.Equal(new TextSelection(changed.Text), deleted.Undo().Selection);
    }

    [Fact]
    public void NormalizingMarkedLineBreaksMovesTheSelectionAndClausesTogether() {
        TextSelection before = new("🌙old!", 5, 2);
        TextSelection marked = new("あ\r\n寿司", 3, 5) {
            Clauses = [new(0, 3, ImeClauseRole.Converted), new(3, 5, ImeClauseRole.TargetConverted)],
        };
        TextEditorState draft = new TextEditorState(before) { Multiline = true }.Compose(marked);

        Assert.Equal(new TextSelection("🌙あ\n寿司!", 4, 6) {
            Marked = Some((2, 6)),
            Clauses = [new(2, 4, ImeClauseRole.Converted), new(4, 6, ImeClauseRole.TargetConverted)],
        }, draft.Selection);
        Assert.Equal(before, draft.FinishComposition(commit: false).Selection);
        TextEditorState finished = draft.FinishComposition();
        Assert.Equal(new TextSelection("🌙あ\n寿司!", 4, 6), finished.Selection);
        Assert.Equal(before, finished.Undo().Selection);
    }

    [Fact]
    public void AWordComposedOverASelectionIsOneStepOfTheHistory() {
        TextSelection written = new("🌙old!", 5, 2);

        TextEditorState committed = new TextEditorState(written).Compose(new("ni", 1, 1)).Compose(new("nihon", 3, 3)).Commit("日本");

        Assert.Equal(new TextSelection("🌙日本!", 4, 4), committed.Selection);
        Assert.False(committed.IsComposing);
        Assert.Equal(written, committed.Undo().Selection);
        Assert.Equal(committed.Selection, committed.Undo().Redo().Selection);
    }

    [Fact]
    public void ACompositionEmptiedByItsInputMethodLeavesNoMarkAndReturnsTheTextItReplaced() {
        TextSelection written = new("a🌙b", 3, 1);

        TextEditorState emptied = new TextEditorState(written).Compose(new("新", 1, 1)).Compose(new("", int.MaxValue, int.MaxValue));

        Assert.Equal(new TextSelection("ab", 1, 1), emptied.Selection);
        Assert.Equal(written, emptied.Undo().Selection);
    }

    [Fact]
    public void AMoveToTheRightGoesRightAcrossAChangeOfDirection() {
        using FontCatalog fonts = new();
        const string Words = "Tower برج میلاد Tehran";
        TextLayout layout = fonts.Layout([Words], new TextStyle { Size = 13f }, CultureInfo.InvariantCulture);

        TextEditorState selected = new TextEditorState(new TextSelection(Words, 2, 8)).Move(CaretDirection.Right, layout: layout);
        float[] stops = [.. toSeq(Enumerable.Range(1, 4)).Scan(new TextEditorState(new TextSelection(Words, 0, 0)),
            (state, _) => state.Move(CaretDirection.Right, TextGranularity.Word, layout: layout)).Map(Across)];

        Assert.Equal(Some(8), selected.Selection.Caret);
        Assert.All(stops.Zip(stops.Skip(1)), static pair => Assert.True(pair.Second > pair.First));
        Assert.Equal(layout.Size.Width, stops[^1], 0.05f);

        float Across(TextEditorState state) => layout.Caret(state.Selection.Focus, state.Selection.Affinity).Primary.Left;
    }
}
