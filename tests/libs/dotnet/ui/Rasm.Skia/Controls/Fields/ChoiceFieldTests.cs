using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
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
        => ui.Open(new ChoiceField<string>(new Bound<string>(new Key.Named("tree"), "Tree", Some("ash"), Observe(edits)) { Settable = true }) {
            Kind = kind, Offered = s_trees, Face = static name => new Item<string>(name),
        }, new SKSize(280f, 320f));

    private static Seq<string> Listed(Mount mount)
        => s_trees.Filter(name => mount.Accessibility.Values.ToSeq().Bind(static tree => tree.Flattened)
            .Exists(node => node.Role == AccessibilityRole.ListItem && node.Properties.Label == Some(name)));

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

    [Fact]
    public void DismissingTheSecondEqualTokenKeepsTheFirstAndAnyLaterAdditions() {
        Atom<Seq<Edit<Seq<string>>>> edits = Atom(Seq<Edit<Seq<string>>>());
        Seq<string> names = ["oak", "ash", "oak"];
        ChoiceField<string> tokens = new(new Bound<Seq<string>>(Pane, "Trees", Some(names), Observe(edits)) { Settable = true });
        View dismiss = Flattened(tokens, ui.Context).Filter(static view => view.Style.Role == Some(StyleRole.Dismiss))[2];

        _ = Assert.IsType<Interaction.Press>(Assert.Single(dismiss.Behavior.Interaction.ToSeq())).Run(SKRect.Empty).Run();

        Assert.Equal(["oak", "ash", "elm"], Assert.Single(edits.Value).Change(names.Add("elm")).ThrowIfFail(), StringComparer.Ordinal);
    }

    [Theory]
    [InlineData("fine", "Fine")]
    [InlineData("coa", "Coarse")]
    public void AnOfferedTokenIsAddedByItsNameOrItsFirstLettersOnlyOnceConfirmed(string typed, string added) {
        Atom<Seq<Edit<Seq<StepSize>>>> edits = Atom(Seq<Edit<Seq<StepSize>>>());
        Seq<StepSize> held = [StepSize.Normal];
        ChoiceField<StepSize> tokens = new(new Bound<Seq<StepSize>>(Pane, "Steps", Some(held), Observe(edits)) { Settable = true });
        Interaction.Enter entry = Assert.Single(Flattened(tokens, ui.Context).Choose(static view => view.Behavior.Interaction).OfType<Interaction.Enter>());

        _ = entry.Text.Write(EditPhase.Preview, typed).Run();
        Assert.Empty(edits.Value);

        _ = entry.Text.Write(EditPhase.Commit, entry.Validate(typed).ThrowIfFail()).Run();
        Assert.Equal(["Normal", added], Assert.Single(edits.Value).Change(held).ThrowIfFail().Map(static item => Item.Of(item).Name), StringComparer.Ordinal);
        Assert.True(entry.Validate("steep").IsFail);
    }
}
