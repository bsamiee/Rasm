using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Skia.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Typography;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextEditorStateTests(RasterFixture raster) {
    [Theory]
    [InlineData("می\u200C", "می")]
    [InlineData("۳\u200C", "۳")]
    [InlineData("مُ", "م")]
    [InlineData("שׁ", "ש")]
    [InlineData("e\u0301", "")]
    [InlineData("👩\u200D🚀", "")]
    [InlineData("葛\U000E0100", "")]
    public void BackspaceUndoesOneKeystrokeOfAJoinedScriptAndAWholeSymbolElsewhere(string text, string expected)
        => Assert.Equal(expected, Edited(text, text.Length, new InputEvent.Pressed(ConsoleKey.Backspace)).Text);

    [Theory]
    [InlineData("سلام دنیا", ConsoleKey.LeftArrow, 9)]
    [InlineData("سلام دنیا", ConsoleKey.RightArrow, 0)]
    [InlineData("hello all", ConsoleKey.LeftArrow, 0)]
    [InlineData("hello all", ConsoleKey.RightArrow, 9)]
    public void CommandWithAnArrowReachesTheEdgeOfTheLineOnThatSide(string text, ConsoleKey arrow, int expected)
        => Assert.Equal(Some(expected), Edited(text, 4, new InputEvent.Pressed(arrow) { Modifiers = KeyModifiers.Primary }).Caret);

    // --- [FIXTURES]

    private TextSelection Edited(string text, int caret, InputEvent.Pressed pressed) {
        Key field = new Key.Named("note");
        View entry = new View.Text(text) {
            Key = field,
            Behavior = Behavior.None with {
                Part = new Part.Enter(new Bound<string>(field, "Note", Some(text), static _ => unitIO) { Settable = true }, new TextRules()),
            },
        };
        HostAppearance host = raster.Host with { Modifiers = ModifierConvention.Apple };
        Mount shown = RasterFixture.Show(raster.Over(new Stage(SKRect.Create(320f, 48f), 1f), Theme.Of(host).Solved(host).ThrowIfFail()), entry, NodaTime.Duration.Zero);
        Mount edited = RasterFixture.Dispatch(shown.Focus(Some(field), NodaTime.Duration.Zero).Next,
            (new InputEvent.SelectText(field, caret, caret), 1, None),
            (pressed, 2, None));
        return Assert.Single(edited.Keys.Entering.ToSeq()).Selection;
    }
}
