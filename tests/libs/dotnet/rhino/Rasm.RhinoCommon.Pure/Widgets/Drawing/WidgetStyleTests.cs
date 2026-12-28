using Rasm.RhinoCommon.Widgets.Drawing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Widgets.Drawing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WidgetStyleTests {
    [Fact]
    public void ALaterSheetReplacesOnlyTheFieldsItStatesInTheSeriesItNames() {
        (WidgetRole, Option<uint>) general = (WidgetRole.Handle, None);
        (WidgetRole, Option<uint>) specific = (WidgetRole.Handle, Some(2u));
        WidgetStyle basis = new() {
            Gap = 4d, OccludedDash = DashPattern.Of(3d, 2d), States = HashMap((WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1.5d, HaloWidth = 0d })),
        };
        WidgetStyle later = new() { OccludedDash = DashPattern.Solid, States = HashMap((WidgetStyleState.Hover, new WidgetStyle { HaloWidth = 2d })) };

        WidgetStyleSheet combined = new WidgetStyleSheet(HashMap((general, basis), (specific, basis))).Combine(new WidgetStyleSheet(HashMap((specific, later))));

        Assert.Equal(basis, combined.Styles[general]);
        Assert.Equal(basis with {
            OccludedDash = DashPattern.Solid,
            States = HashMap((WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1.5d, HaloWidth = 2d })),
        }, combined.Styles[specific]);
    }
}
