using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rhino.ApplicationSettings;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class AppearanceTests {
    [Fact]
    public Task AToolbarShortcutDoesNotReplaceTheMiddleMouseMacroWhenSwitchingBack()
        => RhinoHost.RunAsync(RhinoHost.Bound(
            from original in use(IO.lift(static () => (Mode: GeneralSettings.MiddleMouseMode, Macro: GeneralSettings.MiddleMouseMacro,
                Toolbar: GeneralSettings.MiddleMousePopupToolbar)), static saved => IO.lift(() => {
                    GeneralSettings.MiddleMouseMacro = saved.Macro;
                    GeneralSettings.MiddleMousePopupToolbar = saved.Toolbar;
                    GeneralSettings.MiddleMouseMode = saved.Mode;
                }))
            let macro = new MiddleMouseAction.Script("! _Zoom _Extents")
            let toolbar = new MiddleMouseAction.Toolbar(nameof(AppearanceTests))
            from script in OpenToolbars.MiddleMouse.Write(macro)
            from changed in Scopes.Owned(OpenToolbars.MiddleMouse.Held(toolbar))
            from shown in IO.lift(() => {
                Assert.Equal(MiddleMouseMode.PopupToolbar, GeneralSettings.MiddleMouseMode);
                Assert.Equal(toolbar.Name, GeneralSettings.MiddleMousePopupToolbar);
                Assert.Equal(macro.Text, GeneralSettings.MiddleMouseMacro);
            })
            from restored in changed.Release
            from active in IO.lift(() => {
                Assert.Equal(MiddleMouseMode.RunMacro, GeneralSettings.MiddleMouseMode);
                Assert.Equal(macro.Text, GeneralSettings.MiddleMouseMacro);
            })
            select unit));

    [Fact]
    public Task ClosingAnOlderTabSizeOverrideLeavesTheNewerTabsAndToolbarImagesAlone()
        => RhinoHost.RunAsync(RhinoHost.Bound((
            from original in IO.lift(static () => (Tabs: Toolbar.TabSize, Images: Toolbar.BitmapSize))
            let sizes = Seq(16, 24, 32).Filter(size => size != original.Tabs.Height)
            from first in Scopes.Owned(Appearance.TabIconSize.Held(sizes[0]))
            from second in Scopes.Owned(Appearance.TabIconSize.Held(sizes[1]))
            from closed in first.Release
            from during in IO.lift(static () => (Tabs: Toolbar.TabSize, Images: Toolbar.BitmapSize))
            from ended in second.Release
            select (original, sizes, during)).Map(static row => {
                Assert.Equal(row.sizes[1], row.during.Tabs.Height);
                Assert.Equal(row.original.Images, row.during.Images);
                Assert.Equal(row.original.Tabs, Toolbar.TabSize);
                Assert.Equal(row.original.Images, Toolbar.BitmapSize);
                return unit;
            })));
}
