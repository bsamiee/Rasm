using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Settings;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class AppearanceTests {
    [Fact]
    public Task ClosingAnOlderTabSizeOverrideLeavesTheNewerTabsAndToolbarImagesAlone()
        => RhinoHost.RunAsync(RhinoHost.Bound(
            from original in IO.lift(static () => (Tabs: Toolbar.TabSize, Images: Toolbar.BitmapSize))
            let sizes = new[] { 16, 24, 32 }.Where(size => size != original.Tabs.Height).ToArray()
            from first in Products.Owned(Appearance.TabIconSize.Held(sizes[0]))
            from second in Products.Owned(Appearance.TabIconSize.Held(sizes[1]))
            from closed in first.Release
            from during in IO.lift(static () => (Tabs: Toolbar.TabSize, Images: Toolbar.BitmapSize))
            from ended in second.Release
            from restored in IO.lift(() => {
                Assert.Equal(sizes[1], during.Tabs.Height);
                Assert.Equal(original.Images, during.Images);
                Assert.Equal(original.Tabs, Toolbar.TabSize);
                Assert.Equal(original.Images, Toolbar.BitmapSize);
            })
            select unit));
}
