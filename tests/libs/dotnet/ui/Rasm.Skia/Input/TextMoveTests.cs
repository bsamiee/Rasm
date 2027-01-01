using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Typography;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;

namespace Rasm.Skia.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextMoveTests(RasterFixture raster) {
    private readonly Atom<Seq<Edit<string>>> _edits = Atom(Seq<Edit<string>>());

    [Theory]
    [InlineData("سلام دنیا", ConsoleKey.LeftArrow, 9)]
    [InlineData("سلام دنیا", ConsoleKey.RightArrow, 0)]
    [InlineData("hello all", ConsoleKey.LeftArrow, 0)]
    [InlineData("hello all", ConsoleKey.RightArrow, 9)]
    public void CommandWithAnArrowReachesTheEdgeOfTheLineOnThatSide(string text, ConsoleKey arrow, int expected) {
        Mount focused = Focused(new TextSelection(text, 4, 4));
        Mount moved = Dispatch(focused, (new InputEvent.Pressed(arrow) { Modifiers = KeyModifiers.Primary }, 2));

        Assert.Equal(Some(expected), Session(moved).Selection.Caret);
        Assert.Empty(_edits.Value);
    }

    [Fact]
    public void ProtectingAnEditHidesTextAndGeometryFromAnExistingNode() {
        const string Text = "a👩🏽‍🚀b";
        Mount mounted = Focused(new TextSelection(Text, 6, 3));
        TextSession session = Session(mounted);
        AccessibilityNode node = Field(mounted);
        NavigableText visible = node.Text(session);
        int end = Text.Length - 1;
        Assert.Equal((end, 1), (session.Selection.Anchor, session.Selection.Focus));
        Assert.Equal((1, end), visible.Character(3));
        Assert.Equal((1, end), visible.SelectedRange);
        Assert.True(visible.Geometry.IsSome);
        Assert.NotEmpty(visible.Rectangles(visible.SelectedRange));

        NavigableText masked = node.Text(session with { Rules = session.Rules with { Secret = true } });

        Assert.True(masked.Content.IsNone);
        Assert.True(masked.Spoken(raster.Host.Format).IsNone);
        Assert.True(masked.Selection.IsNone);
        Assert.True(masked.Geometry.IsNone);
        Assert.Equal((0, 0), masked.Character(3));
        Assert.Empty(masked.Rectangles((1, end)));
        Assert.True(masked.Select((1, end)).IsNone);
        Assert.True(masked.Insert("replacement").IsNone);
    }

    [Theory]
    [InlineData('y', KeyModifiers.Primary)]
    [InlineData('z', KeyModifiers.Primary | KeyModifiers.Shift)]
    public void BothAppleRedoShortcutsRestoreACommittedComposition(char key, KeyModifiers modifiers) {
        TextSelection before = new("aold!", 4, 1);
        Mount focused = Focused(before);
        Mount composed = Dispatch(focused, (new InputEvent.Composed("ni", 2), 2), (new InputEvent.Inserted("日") { Unmark = true }, 3));
        Mount undone = Dispatch(composed, (new InputEvent.Pressed('z') { Modifiers = KeyModifiers.Primary }, 4),
            (new InputEvent.Released('z') { Modifiers = KeyModifiers.Primary }, 5));
        Assert.Equal(before, Session(undone).Selection);

        Mount redone = Dispatch(undone, (new InputEvent.Pressed(key) { Modifiers = modifiers }, 6));

        TextSession session = Session(redone);
        Assert.Equal(new TextSelection("a日!", 2, 2), session.Selection);
        Assert.False(session.IsComposing);
        Assert.Equal<Option<string>>([Some("a日!"), Some(before.Text), Some("a日!")], _edits.Value.Map(static edit => edit.Value));
    }

    [Fact]
    public void UndoRestoresTheSelectionWithoutRevivingAPendingAccessibilityEdit() {
        Mount focused = Focused(new TextSelection("a🌙b", 3, 1));
        TextSession original = Session(focused);
        AccessibilityNode node = Field(focused);
        InputEvent pending = Assert.Single(node.Text(original).Insert("late").ToSeq());
        Mount changed = Dispatch(focused, (original.Stamp(new InputEvent.Inserted("日")), 2));
        TextSession written = Session(changed);
        Assert.True(written.CanUndo);
        Assert.Equal("a日b", written.Selection.Text);

        Mount restored = Dispatch(changed, (written.Stamp(new InputEvent.TextInput.Undo()), 3), (pending, 4));
        TextSession undone = Session(restored);
        Assert.Equal(original.Selection, undone.Selection);
        Assert.True(undone.Revision > written.Revision);
        Assert.True(undone.CanRedo);

        InputEvent current = Assert.Single(node.Text(undone).Insert("今").ToSeq());
        Mount replaced = Dispatch(restored, (current, 5));
        TextSession revised = Session(replaced);
        Assert.False(revised.CanRedo);
        Assert.Equal("a今b", revised.Selection.Text);
        Assert.Equal<Option<string>>([Some("a日b"), Some("a🌙b"), Some("a今b")], _edits.Value.Map(static edit => edit.Value));
    }

    [Fact]
    public void CancellingMarkedTextRestoresTheSelectionAndBlurRejectsLateInput() {
        TextSelection selection = new("aold!", 4, 1);
        Mount focused = Focused(selection);
        TextSession before = Session(focused);
        Mount marked = Dispatch(focused, (before.Stamp(new InputEvent.Composed("漢", 1)), 2),
            (before.Stamp(new InputEvent.Inserted("stale")), 3));
        TextSession composing = Session(marked);
        Assert.Equal("a漢!", composing.Selection.Text);
        Assert.Equal(Some((1, 2)), composing.Selection.Marked);

        Mount restored = Dispatch(marked, (composing.Stamp(new InputEvent.TextInput.CancelComposition()), 4));
        TextSession current = Session(restored);
        Assert.Equal(selection, current.Selection);
        Assert.Equal(focused.Focused, restored.Focused);
        Assert.Empty(_edits.Value);

        Mount written = Dispatch(restored, (current.Stamp(new InputEvent.Inserted("字")), 5));
        TextSession revised = Session(written);
        Mount blurred = Dispatch(written, (new InputEvent.Unfocused(), 6), (revised.Stamp(new InputEvent.Inserted("late")), 7));

        Assert.True(blurred.Focused.IsNone);
        Assert.True(blurred.Keys.Entering.IsNone);
        Assert.Equal<(EditPhase, Option<string>)>([(EditPhase.Preview, Some("a字!")), (EditPhase.Cancel, Some(selection.Text))],
            _edits.Value.Map(static edit => (edit.Phase, edit.Value)));
    }

    private static TextSession Session(Mount mount) => Assert.Single(mount.Keys.Entering.ToSeq());
    private static AccessibilityNode Field(Mount mount) => Assert.Single(mount.Accessibility[Pane].Flattened, static node => node.Role == AccessibilityRole.TextBox);

    private Mount Focused(TextSelection selection) {
        Key field = new Key.Named("note");
        View entry = new View.Text(selection.Text) {
            Key = field,
            Behavior = Behavior.None with {
                Interaction = new Interaction.Enter(Recorded(field, "Note", Some(selection.Text), _edits), new()),
            },
        };
        HostAppearance host = raster.Host with { Modifiers = ModifierConvention.Apple };
        Mount shown = raster.Open(new View.Layers(entry), new SKSize(320f, 48f), host.Solved().ThrowIfFail());
        return Dispatch(shown.Focus(Some(field), NodaTime.Duration.Zero).Next, (new InputEvent.Act(field, selection), 1));
    }
}
