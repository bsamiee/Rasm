using Rasm.RhinoCommon.Widgets;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WidgetStyleTests {
    [Fact]
    public void WidgetStyleAndStyleSheetSatisfyMonoidIdentityAssociativityAndRightBiasMerge() {
        WidgetStyle a = new() { Opacity = Some<Scalar>(0.5d), Gap = 4d, States = HashMap((WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1.2d })) };
        WidgetStyle b = new() { Opacity = Some<Scalar>(0.8d), Tracking = 1.5d, States = HashMap((WidgetStyleState.Hover, new WidgetStyle { HaloWidth = 2d })) };
        WidgetStyle c = new() { Gap = 8d, Uppercase = true };

        Assert.Equal(a, WidgetStyle.Empty.Combine(a));
        Assert.Equal(a, a.Combine(WidgetStyle.Empty));
        WidgetStyle ab = a.Combine(b);
        Assert.Equal(b.Opacity, ab.Opacity);
        Assert.Equal(Some(4d), ab.Gap);
        Assert.Equal(Some(1.2d), ab.States[WidgetStyleState.Hover].WidthFactor);
        Assert.Equal(Some(2d), ab.States[WidgetStyleState.Hover].HaloWidth);
        Assert.Equal(ab.Combine(c), a.Combine(b.Combine(c)));

        WidgetStyleSheet s1 = new(HashMap(((WidgetRole.Handle, Option<uint>.None), a)));
        WidgetStyleSheet s2 = new(HashMap(((WidgetRole.Handle, Option<uint>.None), b)));
        WidgetStyleSheet s3 = new(HashMap(((WidgetRole.Line, Option<uint>.None), c)));

        Assert.Equal(s1, WidgetStyleSheet.Empty.Combine(s1));
        Assert.Equal(s1, s1.Combine(WidgetStyleSheet.Empty));
        Assert.Equal(ab, s1.Combine(s2).Styles[(WidgetRole.Handle, None)]);
        Assert.Equal(s1.Combine(s2).Combine(s3), s1.Combine(s2.Combine(s3)));
    }
}
