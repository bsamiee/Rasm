using Rasm.Editing;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Navigation;
using Xunit;

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OutlineRowTests {
    private sealed record TreeItem(string Name, Seq<TreeItem> Children);

    [Fact]
    public void FilteringAnOutlineKeepsMatchingAncestorsAtTheirOriginalDepth() {
        TreeItem leafA = new("a", []);
        TreeItem leafB = new("b", []);
        TreeItem branch1 = new("branch-1", [leafA, leafB]);
        TreeItem leafC = new("c", []);
        TreeItem branch2 = new("branch-2", [leafC]);
        TreeItem root = new("root", [branch1, branch2]);

        HashSet<string> opened = ["root", "branch-1"];
        Seq<OutlineRow<TreeItem>> rows = OutlineRow<TreeItem>.Flatten(
            [root],
            static node => node.Children,
            static node => new Key.Named(node.Name),
            (node, _) => opened.Contains(node.Name),
            Some<Func<TreeItem, bool>>(static node => node.Name is "b" or "c"));

        Assert.Equal(
            Seq(("root", 0, DisclosureState.Open), ("branch-1", 1, DisclosureState.Open), ("b", 2, DisclosureState.Leaf), ("branch-2", 1, DisclosureState.Closed)),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Disclosure)));
        Assert.Equal<Option<bool>>([true, true, None, false], rows.Map(static row => row.Disclosure.Expanded));
    }
}
