using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Input;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Skia.Text;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ControlsTests(RasterFixture ui) {
    private static readonly Key s_current = new Key.Named("current");

    private static bool Shows(AccessibilityNode node, Key key)
        => node.Key is Key.Path { Segments: var path }
            && path.Last == Some(key) && !path.Init.Exists(segment => segment == key);

    // --- [NAVIGATION]

    [Fact]
    public void TabsTooNarrowForEveryItemKeepTheChosenOneAndOfferTheRest() {
        Seq<Key> items = [new Key.Named("one"), new Key.Named("two"), new Key.Named("three"), new Key.Named("four")];
        Key active = items[2];
        Tabs tabs = new(items.Map(static key => new Destination(key, new Item<Key>(key.Identifier))), new Bound<Key>(new Key.Named("tabs"), "Tabs", Some(active), static _ => unitIO));

        Seq<AccessibilityNode> shown = ui.Open(tabs, new SKSize(90f, 80f)).Accessibility[RasterFixture.Pane].Flattened;
        Assert.Contains(shown, node => Shows(node, active));
        Assert.True(items.Exists(item => !shown.Exists(node => Shows(node, item))));
        Assert.Contains(shown, static node => node.Role == AccessibilityRole.PopUpButton);
    }

    [Fact]
    public void ConfirmingTheFinalStepCannotFinishWithAnEarlierRefusal() {
        Key first = new Key.Ordinal(0u);
        Key last = new Key.Ordinal(1u);
        Atom<Seq<Unit>> finished = Atom(Seq<Unit>());
        Steps flow = new([
            new(first, new Item<Key>("Check")),
            new(last, new Item<Key>("Finish")),
        ], new Bound<Key>(s_current, "Current", Some(last), static _ => unitIO), Observe(finished)(unit)) {
            Valid = key => key == first ? Fault.Of(SkiaReason.Missing, first) : unit,
        };
        Mount shown = ui.Open(flow, new SKSize(360f, 180f));
        AccessibilityNode done = Assert.Single(shown.Accessibility[RasterFixture.Pane].Flattened,
            static node => node.Role == AccessibilityRole.Button && node.Phase.Has(StyleState.Primary));

        _ = Dispatch(shown, (new InputEvent.Perform(InputAction.Confirm, new EventTarget.Element(done.Key)), 1, None));

        Assert.True(done.Phase.Has(StyleState.Disabled));
        Assert.Empty(finished.Value);
    }

    // --- [SEARCH]

    public static TheoryData<string, string, string[]> SearchHits
        => new() {
            { "cafe", "CAFÉ Latte", ["CAFÉ"] },
            { "r*me", "My Résumé File", ["R", "mé"] },
            { "file my", "My Résumé File", ["My", "File"] },
            { "cafe", "Espresso", [] },
        };

    [Theory]
    [MemberData(nameof(SearchHits))]
    public void SearchMarksOnlyTheMatchedCharactersWithoutRewritingTheSource(string query, string source, string[] expected) {
        Seq<Span> marked = Search.Of(query).Marked(source, CultureInfo.InvariantCulture);

        Assert.Equal(source, string.Concat(marked.Map(static span => span.Text)));
        Assert.Equal(expected, marked.Filter(static span => span.Role == Some(StyleRole.Mark)).Map(static span => span.Text), StringComparer.Ordinal);
    }

    // --- [TEXT]

    [Theory]
    [InlineData(1d, "1 sheet for Ada")]
    [InlineData(3d, "3 sheets for Ada")]
    public void AParentCultureTranslationReordersNamedArgumentsAroundAPlural(double count, string expected) {
        Messages messages = new(static (culture, _) => culture.Equals(CultureInfo.GetCultureInfo("en"))
            ? Some("{count, plural, one {# sheet} other {# sheets}} for {owner}")
            : None);

        Assert.Equal(expected, messages.Write(CultureInfo.GetCultureInfo("en-GB"), "{owner} has {count}", ("owner", "Ada"), (nameof(count), count)));
    }
}
