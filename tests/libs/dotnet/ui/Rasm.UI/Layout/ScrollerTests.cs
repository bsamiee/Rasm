using System.Numerics;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScrollerTests {

    [Fact]
    public void ScrollerRevealsTargetsSnapsToStopsAndHonorsKeepsEnd() {
        Overflow overflow = new(Content: 500f, Viewport: 100f);
        Assert.Equal(400f, overflow.Max);
        Assert.Equal(0f, overflow.Clamped(-20f));
        Assert.Equal(400f, overflow.Clamped(900f));

        Scroller scroller = new([], [], PhysicalAxis.Vertical, Value: 100f, overflow, ThumbRatio: 1f, Step: 40f) {
            Stops = [0f, 120f, 250f, 400f],
            KeepsEnd = true,
        };

        Assert.Equal(float.PositiveInfinity, scroller.Held(400f));
        Assert.Equal(150f, scroller.Held(150f));

        Assert.Equal(Some(120f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, 1, Granularity.Step)));
        Assert.Equal(Some(0f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, -1, Granularity.End)));
        Assert.Equal(Some(400f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, 1, Granularity.End)));
        Assert.True(scroller.Navigated(new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)).IsNone);

        SKRect viewport = SKRect.Create(0f, 100f, 100f, 100f);
        Assert.Equal(-30f, scroller.Revealing(viewport, SKRect.Create(0f, 70f, 100f, 20f)), precision: 3);
        Assert.Equal(0f, scroller.Revealing(viewport, SKRect.Create(0f, 120f, 100f, 20f)), precision: 3);
        Assert.Equal(50f, scroller.Revealing(viewport, SKRect.Create(0f, 230f, 100f, 20f)), precision: 3);

        Assert.True(scroller.Scrolls(new Vector2(2f, 10f)));
        Assert.False(scroller.Scrolls(new Vector2(10f, 2f)));
    }
}
