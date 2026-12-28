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
    public Task AToolbarShortcutDoesNotReplaceTheMiddleMouseMacroWhenSwitchingBack() {
        const string Macro = "! _Zoom _Extents";
        return RhinoHost.RunAsync(RhinoHost.Bound(
            from script in OpenToolbars.MiddleMouse.Held((MiddleMouseMode.RunMacro, Macro))
            from popup in Scopes.Owned(OpenToolbars.MiddleMouse.Held((MiddleMouseMode.PopupToolbar, nameof(AppearanceTests))))
            from during in IO.lift(static () => (GeneralSettings.MiddleMouseMode, GeneralSettings.MiddleMousePopupToolbar, GeneralSettings.MiddleMouseMacro))
            from closed in popup.Release
            from after in IO.lift(static () => (GeneralSettings.MiddleMouseMode, GeneralSettings.MiddleMouseMacro))
            from compared in IO.lift(() => {
                Assert.Equal((MiddleMouseMode.PopupToolbar, nameof(AppearanceTests), Macro), during);
                Assert.Equal((MiddleMouseMode.RunMacro, Macro), after);
            })
            select unit));
    }

    [Fact]
    public Task AnOlderTabSizeThatEndsLeavesTheNewerOneAndTheToolbarImagesAlone() {
        IO<(System.Drawing.Size Tabs, System.Drawing.Size Images)> shown = IO.lift(static () => (Toolbar.TabSize, Toolbar.BitmapSize));
        return RhinoHost.RunAsync(RhinoHost.Bound(
            from original in shown
            let sizes = Seq(16, 24, 32).Filter(size => size != original.Tabs.Height)
            from first in Scopes.Owned(Appearance.TabIconSize.Held(sizes[0]))
            from second in Scopes.Owned(Appearance.TabIconSize.Held(sizes[1]))
            from closed in first.Release
            from during in shown
            from ended in second.Release
            from after in shown
            from compared in IO.lift(() => {
                Assert.Equal((sizes[1], original.Images), (during.Tabs.Height, during.Images));
                Assert.Equal(original, after);
            })
            select unit));
    }
}
