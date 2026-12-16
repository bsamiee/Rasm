using System.Globalization;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DiffTests {

    // --- [FIXTURES]

    private static Seq<View> Flattened(View root, Context context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Drawn(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Bind(child => Flattened(child, context)));

    // --- [HUNKS]

    [Fact]
    public void DiffDrawnPairsOrderedHunksWithLinkedScroll() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        CodeView left = new(["a", "b", "c", "d"]);
        CodeView right = new(["a", "B1", "B2", "c", "d"]);
        Key diffKey = new Key.Named("diff");
        Diff diff = new(left, right, [(1..2, 1..3)]) { Key = diffKey };

        Seq<View> view = Flattened(diff.Drawn(context), context);
        Seq<View.Scroll> linked = view.Choose(static node => node.Case<View.Scroll>()).Filter(scroll => scroll.Rules.Follows == Some(Seq(diffKey)));
        Assert.Equal(2, linked.Count);
        Seq<View.List> panes = view.Choose(static node => node.Case<View.List>());
        Assert.Equal(2, panes.Count);
        Assert.Equal(panes[0].Keys.Count, panes[1].Keys.Count);
        Assert.Equal(5, panes[0].Keys.Count);

        Diff unsorted = new(left, right, [(3..4, 4..5), (1..2, 1..3)]) { Key = diffKey };
        Seq<View.List> unsortedPanes = Flattened(unsorted.Drawn(context), context).Choose(static node => node.Case<View.List>());
        Assert.Equal(2, unsortedPanes.Count);
        Assert.Equal(5, unsortedPanes[0].Keys.Count);
        Assert.Equal(5, unsortedPanes[1].Keys.Count);
    }
}
