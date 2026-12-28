using Rasm.Editing;
using Rasm.Skia.Controls.Collections;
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
            Seq(("root", 0, Some(value: true)), ("branch-1", 1, Some(value: true)), ("b", 2, Option<bool>.None), ("branch-2", 1, Some(value: false))),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Expanded)));
    }
}
