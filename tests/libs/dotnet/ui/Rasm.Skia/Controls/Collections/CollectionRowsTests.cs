using Rasm.Editing;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Navigation;
using Xunit;

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CollectionRowsTests {
    private sealed record TreeItem(string Name, params Seq<TreeItem> Children);

    [Fact]
    public void FilteringAnOutlineKeepsMatchingAncestorsAtTheirOriginalDepth() {
        TreeItem root = new("root", new TreeItem("branch-1", new TreeItem("a"), new TreeItem("b")), new TreeItem("branch-2", new TreeItem("c")));

        Seq<OutlineRow<TreeItem>> rows = OutlineRow<TreeItem>.Flatten([root], static node => node.Children, static node => new Key.Named(node.Name),
            static (node, _) => node.Name is "root" or "branch-1", Some<Func<TreeItem, bool>>(static node => node.Name is "b" or "c"));

        Assert.Equal(
            Seq(("root", 0, DisclosureState.Open), ("branch-1", 1, DisclosureState.Open), ("b", 2, DisclosureState.Leaf), ("branch-2", 1, DisclosureState.Closed)),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Disclosure)));
    }
}
