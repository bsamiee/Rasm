using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Mounting;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ChoiceFieldTests(RasterFixture ui) {
    private static readonly Seq<string> s_trees = ["oak", "olive", "ash"];

    private Mount Opened(ControlKind kind, Atom<Seq<Edit<string>>> edits)
        => ui.Open(new ChoiceField<string>(new Chosen<string>.One(new Bound<string>(new Key.Named("tree"), "Tree", Some("ash"), Observe(edits)) { Settable = true })) {
            Kind = kind, Offered = s_trees, Face = static name => new Item<string>(name),
        }, new SKSize(280f, 320f));

    private static Seq<string> Listed(Mount mount)
        => s_trees.Filter(name => mount.Spoken.Values.ToSeq().Bind(static tree => tree.Flattened).Exists(node => node.Role == AccessRole.ListItem && node.Spoken.Label == Some(name)));

    [Fact]
    public void PressingAChoiceInItsMenuCommitsItOnceAndClosesTheMenu() {
        Atom<Seq<Edit<string>>> edits = Atom(Seq<Edit<string>>());
        Mount opened = Dispatch(Opened(ControlKind.Menu, edits), (new InputEvent.Perform(InputAction.Next, new EventTarget.Focused()), 1, None),
            (new InputEvent.Pressed(ConsoleKey.Enter), 2, None), (new InputEvent.Pressed(ConsoleKey.UpArrow), 3, None));
        Assert.Equal(s_trees, Listed(opened));
        Assert.Empty(edits.Value);

        Mount chosen = Dispatch(opened, (new InputEvent.Pressed(ConsoleKey.Enter), 4, None));

        Assert.Empty(Listed(chosen));
        Edit<string> edit = Assert.Single(edits.Value);
        Assert.Equal((EditPhase.Commit, "olive"), (edit.Phase, edit.Change("ash").ThrowIfFail()));
    }

    [Fact]
    public void AChoiceTypedByItsFirstLettersFiltersTheListAndTakesTheFirstMatch() {
        Atom<Seq<Edit<string>>> edits = Atom(Seq<Edit<string>>());
        Mount typed = Dispatch(Opened(ControlKind.Text, edits), (new InputEvent.Perform(InputAction.Next, new EventTarget.Focused()), 1, None),
            (new InputEvent.Perform(InputAction.SelectAll, new EventTarget.Focused()), 2, None), (new InputEvent.Inserted("o"), 3, None));
        Assert.Equal(["oak", "olive"], Listed(typed), StringComparer.Ordinal);
        Assert.Empty(edits.Value);

        _ = Dispatch(typed, (new InputEvent.Pressed(ConsoleKey.Enter), 4, None));

        Assert.Equal("oak", Assert.Single(edits.Value.Filter(static edit => edit.Phase == EditPhase.Commit)).Change("ash").ThrowIfFail());
    }
}
