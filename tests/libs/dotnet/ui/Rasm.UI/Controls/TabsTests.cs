using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TabsTests {

    // --- [FIXTURES]

    private static readonly Key s_pane = new Key.Named("pane");

    private static bool Shows(AccessibilityNode node, Key key) => node.Key is Key.Path { Segments: var path } && path.Last == Some(key);

    // --- [OVERFLOW]

    [Fact]
    public void TabsTooNarrowForEveryItemKeepTheChosenOneAndOfferTheRest() {
        using Shaping shaping = new();
        Seq<Key> items = [new Key.Named("one"), new Key.Named("two"), new Key.Named("three"), new Key.Named("four")];
        Key active = items[2];
        Tabs tabs = new(items, static key => new Item<Key>(key.Identifier), new Bound<Key>(new Key.Named("tabs"), "Tabs", Some(active), static _ => unitIO));

        Seq<AccessibilityNode> shown = Mount.Over(new Stage(SKRect.Create(90f, 40f), 1f), ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping)
            .Show([new PaneContent(s_pane, new Place.Floating(UnitPoint.Start), Tier.Panel, tabs) { Width = Sizing.Fill }], NodaTime.Duration.Zero)
            .ThrowIfFail().Next.Spoken[s_pane].Flattened;
        Assert.Contains(shown, node => Shows(node, active));
        Assert.True(items.Exists(item => !shown.Exists(node => Shows(node, item))));
        Assert.Contains(shown, static node => node.Role == AccessRole.PopUpButton);
    }
}
