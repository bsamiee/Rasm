using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextMoveTests(RasterFixture raster) {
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
                Interaction = new Interaction.Enter(new Bound<string>(field, "Note", Some(text), static _ => unitIO) { Settable = true }, new TextRules()),
            },
        };
        HostAppearance host = raster.Host with { Modifiers = ModifierConvention.Apple };
        Mount shown = RasterFixture.Show(raster.Over(new Stage(SKRect.Create(320f, 48f), 1f), host.Solved().ThrowIfFail()), new View.Layers(entry), NodaTime.Duration.Zero);
        Mount edited = RasterFixture.Dispatch(shown.Focus(Some(field), NodaTime.Duration.Zero).Next,
            (new InputEvent.Act(field, new TextSelection(text, caret, caret)), 1, None),
            (pressed, 2, None));
        return Assert.Single(edited.Keys.Entering.ToSeq()).Selection;
    }
}
