using CsCheck;
using Rasm.RhinoCommon.Widgets;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WidgetStyleTests {
    [Fact]
    public void LaterHoverRulesOverrideOnlyTheFieldsTheySpecifyInTheirOwnSeries()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100], Gen.Int[1, 100]).Sample(static (width, gap, halo) => {
            WidgetStyleState hover = WidgetStyleState.Hover;
            (WidgetRole, Option<uint>) specific = (WidgetRole.Handle, Some(2u));
            (WidgetRole, Option<uint>) general = (WidgetRole.Handle, None);
            WidgetStyle baseRule = new() { Gap = (double)gap, States = HashMap((hover, new WidgetStyle { WidthFactor = (double)width, HaloWidth = 0d })) };
            WidgetStyle overrideRule = new() { States = HashMap((hover, new WidgetStyle { HaloWidth = (double)halo })) };
            WidgetStyleSheet first = new(HashMap((general, baseRule), (specific, baseRule)));
            WidgetStyleSheet second = new(HashMap((specific, overrideRule)));
            WidgetStyleSheet combined = first.Combine(second);
            Assert.Equal(baseRule, combined.Styles[general]);
            Assert.Equal(Some((double)gap), combined.Styles[specific].Gap);
            WidgetStyle focused = combined.Styles[specific].States[hover];
            Assert.Equal(Some((double)width), focused.WidthFactor);
            Assert.Equal(Some((double)halo), focused.HaloWidth);
        });
}
