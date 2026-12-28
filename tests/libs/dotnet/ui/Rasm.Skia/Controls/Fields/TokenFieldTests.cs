using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TokenFieldTests(RasterFixture ui) {
    [Fact]
    public void DismissingTheSecondEqualTokenKeepsTheFirstAndAnyLaterAdditions() {
        Atom<Seq<Edit<Seq<string>>>> edits = Atom(Seq<Edit<Seq<string>>>());
        Seq<string> names = ["oak", "ash", "oak"];
        TokenField<string> tokens = new(new Bound<Seq<string>>(Pane, "Trees", Some(names), Observe(edits)) { Settable = true });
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
        TokenField<StepSize> tokens = new(new Bound<Seq<StepSize>>(Pane, "Steps", Some(held), Observe(edits)) { Settable = true });
        Interaction.Enter entry = Assert.Single(Flattened(tokens, ui.Context).Choose(static view => view.Behavior.Interaction).OfType<Interaction.Enter>());

        _ = entry.Text.Write(EditPhase.Preview, typed).Run();
        Assert.Empty(edits.Value);

        _ = entry.Text.Write(EditPhase.Commit, entry.Validate(typed).ThrowIfFail()).Run();
        Assert.Equal(["Normal", added], Assert.Single(edits.Value).Change(held).ThrowIfFail().Map(static item => Item.Of(item).Name), StringComparer.Ordinal);
        Assert.True(entry.Validate("steep").IsFail);
    }
}
