using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OutlinerTests {

    // --- [FLATTENING]

    [Fact]
    public void OutlinerFlattenRespectsCollapseDepthAndAncestorRetention() {
        TreeItem leafA = new("a", []);
        TreeItem leafB = new("b", []);
        TreeItem branch1 = new("branch-1", [leafA, leafB]);
        TreeItem leafC = new("c", []);
        TreeItem branch2 = new("branch-2", [leafC]);
        TreeItem root = new("root", [branch1, branch2]);

        HashSet<string> opened = ["root", "branch-1"];
        Seq<OutlineRow<TreeItem>> rows = Outliner.Flatten(
            [root],
            static node => node.Children,
            static node => new Key.Named(node.Name),
            node => opened.Contains(node.Name),
            static node => node.Name is "b" or "c");

        Assert.Equal(
            Seq(("root", 0, Some(value: true)), ("branch-1", 1, Some(value: true)), ("b", 2, None), ("branch-2", 1, Some(value: false))),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Open)));
    }

    // --- [SUPPORT]

    private sealed record TreeItem(string Name, Seq<TreeItem> Children);
}
