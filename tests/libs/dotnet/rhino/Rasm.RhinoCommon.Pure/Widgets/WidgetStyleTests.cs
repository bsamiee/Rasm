using CsCheck;
using Rasm.RhinoCommon.Widgets.Drawing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Widgets;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WidgetStyleTests {
    [Fact]
    public void LaterHoverRulesOverrideOnlyTheFieldsTheySpecifyInTheirOwnSeries()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100], Gen.Int[1, 100]).Sample(static (width, gap, halo) => {
            WidgetStyleState hover = WidgetStyleState.Hover;
            (WidgetRole, Option<uint>) specific = (WidgetRole.Handle, Some(2u));
            (WidgetRole, Option<uint>) general = (WidgetRole.Handle, None);
            DashPattern dash = DashPattern.Validated(width, gap, halo).ThrowIfFail();
            WidgetStyle baseRule = new() {
                Gap = gap, Dash = dash, OccludedDash = dash,
                States = HashMap((hover, new WidgetStyle { WidthFactor = width, HaloWidth = 0d })),
            };
            WidgetStyle overrideRule = new() { OccludedDash = DashPattern.Solid, States = HashMap((hover, new WidgetStyle { HaloWidth = halo })) };
            WidgetStyleSheet first = new(HashMap((general, baseRule), (specific, baseRule)));
            WidgetStyleSheet second = new(HashMap((specific, overrideRule)));
            WidgetStyleSheet combined = first.Combine(second);
            Assert.Equal(baseRule, combined.Styles[general]);
            Assert.Equal(Some((double)gap), combined.Styles[specific].Gap);
            Assert.Equal(Some(dash), combined.Styles[specific].Dash);
            Assert.Equal(Some(DashPattern.Solid), combined.Styles[specific].OccludedDash);
            Assert.Equal(Seq((double)width, (double)gap, (double)halo, width, gap, halo), dash.Cycle);
            WidgetStyle focused = combined.Styles[specific].States[hover];
            Assert.Equal(Some((double)width), focused.WidthFactor);
            Assert.Equal(Some((double)halo), focused.HaloWidth);
        });
}
