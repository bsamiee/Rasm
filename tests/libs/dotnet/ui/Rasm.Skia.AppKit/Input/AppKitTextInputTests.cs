using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.AppKit.Input;
using Rasm.Skia.Input;
using Rasm.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.AppKit.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AppKitTextInputTests {
    private const string Paragraphs = "one\ntwo three\nfour";

    private static InputEvent Sent(string selector, int caret) {
        using NSView pane = new();
        Atom<Seq<InputEvent>> sent = Atom(Seq<InputEvent>());
        TextSession session = new(new Key.Ordinal(1u), new Key.Ordinal(2u), new TextSelection(Paragraphs, caret, caret), new TextRules { Lines = 9 }) { Frame = SKRect.Create(200f, 80f) };
        using AppKitTextInput client = new(pane, session, input => sent.SwapIO(prior => prior.Add(input)).Map(static _ => true).Run(), static _ => false);

        client.Commanded(new Selector(selector));

        return Assert.Single(sent.Value);
    }

    [Theory]
    [InlineData("moveToBeginningOfParagraph:", 8, 4, 4)]
    [InlineData("moveToBeginningOfParagraph:", 4, 4, 4)]
    [InlineData("moveToEndOfParagraph:", 8, 13, 13)]
    [InlineData("moveToBeginningOfParagraphAndModifySelection:", 8, 8, 4)]
    [InlineData("moveToEndOfParagraphAndModifySelection:", 8, 8, 13)]
    public Task AParagraphSelectorStaysInTheParagraphOfTheCaret(string selector, int caret, int anchor, int focus)
        => TestHost.RunAsync(() => {
            InputEvent.SelectText selected = Assert.IsType<InputEvent.SelectText>(Sent(selector, caret));

            Assert.Equal((anchor, focus), (selected.Start, selected.End));
        });

    [Theory]
    [InlineData("deleteToEndOfParagraph:", 8, 8, 13)]
    [InlineData("deleteToEndOfParagraph:", 13, 13, 14)]
    [InlineData("deleteToBeginningOfParagraph:", 8, 4, 8)]
    public Task DeletingToTheEdgeOfAParagraphTakesItsBreakOnlyFromTheEnd(string selector, int caret, int start, int end)
        => TestHost.RunAsync(() => {
            InputEvent.Inserted deleted = Assert.IsType<InputEvent.Inserted>(Sent(selector, caret));

            Assert.Equal(("", Some((start, end))), (deleted.Text, deleted.Replaced));
        });
}
