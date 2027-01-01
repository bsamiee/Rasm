using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Hosting;
using Rasm.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.AppKit.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AppKitTextInputTests {
    private const string Paragraphs = "one\ntwo three\nfour";

    [Theory]
    [InlineData("moveParagraphForwardAndModifySelection:", CaretDirection.Forward, 3, 8)]
    [InlineData("moveParagraphBackwardAndModifySelection:", CaretDirection.Backward, 5, 0)]
    public Task ExtendingAcrossAParagraphBreakKeepsTheOriginalAnchor(string selector, CaretDirection direction, int anchor, int focus)
        => CommandAsync<InputEvent.TextInput.Move>(selector, "one\r\ntwo", anchor, (editor, move) => {
            Assert.Equal((direction, TextGranularity.Paragraph, true), (move.Direction, move.By, move.Extend));
            TextSelection selected = editor.Move(move.Direction, move.By, move.Extend).Selection;
            Assert.Equal((anchor, focus), (selected.Anchor, selected.Focus));
        });

    [Theory]
    [InlineData("moveToBeginningOfParagraph:", 8, 4, 4)]
    [InlineData("moveToBeginningOfParagraph:", 4, 4, 4)]
    [InlineData("moveToEndOfParagraph:", 8, 13, 13)]
    [InlineData("moveToBeginningOfParagraphAndModifySelection:", 8, 8, 4)]
    [InlineData("moveToEndOfParagraphAndModifySelection:", 8, 8, 13)]
    public Task AParagraphSelectorStaysInTheParagraphOfTheCaret(string selector, int caret, int anchor, int focus)
        => CommandAsync<InputEvent.TextInput.Select>(selector, Paragraphs, caret,
            (_, selected) => Assert.Equal(new TextSelection(Paragraphs, anchor, focus), selected.Wanted));

    [Theory]
    [InlineData("deleteToEndOfParagraph:", Paragraphs, 8, 8, 13, "one\ntwo \nfour")]
    [InlineData("deleteToEndOfParagraph:", Paragraphs, 13, 13, 14, "one\ntwo threefour")]
    [InlineData("deleteToBeginningOfParagraph:", Paragraphs, 8, 4, 8, "one\nthree\nfour")]
    [InlineData("deleteToEndOfParagraph:", "one\r\ntwo", 3, 3, 5, "onetwo")]
    public Task DeletingToTheEdgeOfAParagraphTakesItsBreakOnlyFromTheEnd(string selector, string text, int caret, int start, int end, string expected)
        => CommandAsync<InputEvent.Inserted>(selector, text, caret, (editor, deleted) => {
            Assert.Equal(("", Some((start, end))), (deleted.Text, deleted.Replaced));
            TextEditorState edited = editor.Commit(deleted.Text, deleted.Replaced, deleted.Unmark);
            Assert.Equal(new TextSelection(expected, start, start), edited.Selection);
            Assert.Equal(editor.Selection, edited.Undo().Selection);
        });

    private static Task CommandAsync<T>(string selector, string text, int caret, Action<TextEditorState, T> observe) where T : InputEvent.TextInput
        => TestHost.RunAsync(() => {
            using NSView pane = new();
            Atom<Seq<InputEvent>> sent = Atom(Seq<InputEvent>());
            TextEditorState editor = new(new TextSelection(text, caret, caret)) { Multiline = true };
            TextSession session = new(new Key.Ordinal(1u), new Key.Ordinal(2u), editor.Selection, new TextRules { Lines = 9 }) { Frame = SKRect.Create(200f, 80f), Revision = 7 };
            using AppKitTextInput client = new(pane, session, input => sent.SwapIO(prior => prior.Add(input)).Map(static _ => true).Run(), static _ => false);

            client.Commanded(new Selector(selector));

            T command = Assert.IsType<T>(Assert.Single(sent.Value));
            Assert.Equal((Some(session.Pane), Some(session.Field), Some(session.Revision)), (command.Pane, command.Field, command.Revision));
            observe(editor, command);
        });
}
