using Rasm.Editing;
using Rasm.Editing.Properties;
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

public sealed class ChoiceFieldTests(RasterFixture ui) {
    [Fact]
    public void DismissingTheSecondEqualTokenKeepsTheFirstAndAnyLaterAdditions() {
        Atom<Seq<Edit<Seq<string>>>> edits = Atom(Seq<Edit<Seq<string>>>());
        Seq<string> names = ["oak", "ash", "oak"];
        ChoiceField<string> tokens = new(new Bound<Seq<string>>(Pane, "Trees", Some(names), Observe(edits)) { Settable = true });
        View dismiss = Flattened(tokens, ui.Context).Filter(static view => view.Style.Role == Some(StyleRole.Dismiss))[2];

        _ = Assert.IsType<Interaction.Press>(Assert.Single(dismiss.Behavior.Interaction.ToSeq())).Run(SKRect.Empty).Run();

        Assert.Equal(["oak", "ash", "elm"], Assert.Single(edits.Value).Change(names.Add("elm")).ThrowIfFail(), StringComparer.Ordinal);
    }
}
