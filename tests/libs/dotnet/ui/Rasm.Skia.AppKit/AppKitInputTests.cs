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
    [InlineData("moveToBeginningOfParagraph:", 8, 4, 4)]
    [InlineData("moveToBeginningOfParagraph:", 4, 4, 4)]
    [InlineData("moveToEndOfParagraph:", 8, 13, 13)]
    [InlineData("moveToBeginningOfParagraphAndModifySelection:", 8, 8, 4)]
    [InlineData("moveToEndOfParagraphAndModifySelection:", 8, 8, 13)]
    public Task AParagraphSelectorStaysInTheParagraphOfTheCaret(string selector, int caret, int anchor, int focus)
        => TestHost.RunAsync(() => {
            TextSelection wanted = Assert.IsType<TextSelection>(Assert.IsType<InputEvent.Act>(Sent(selector, caret)).Action.Value);

            Assert.Equal((anchor, focus), (wanted.Anchor, wanted.Focus));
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

    private static InputEvent Sent(string selector, int caret) {
        using NSView pane = new();
        Atom<Seq<InputEvent>> sent = Atom(Seq<InputEvent>());
        TextSession session = new(new Key.Ordinal(1u), new Key.Ordinal(2u), new TextSelection(Paragraphs, caret, caret), new TextRules { Lines = 9 }) { Frame = SKRect.Create(200f, 80f) };
        using AppKitTextInput client = new(pane, session, input => sent.SwapIO(prior => prior.Add(input)).Map(static _ => true).Run(), static _ => false);

        client.Commanded(new Selector(selector));

        return Assert.Single(sent.Value);
    }
}
