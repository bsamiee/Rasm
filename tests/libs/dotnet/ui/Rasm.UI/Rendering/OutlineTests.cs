using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OutlineTests {

    [Fact]
    public void ContinuousCurveWithOversizedCornerRadiusStaysWithinFrameBounds() {
        using Shaping shaping = new();
        StyleSheet sheet = new(HashMap((StyleRole.Card, new ViewStyle {
            Curve = CornerCurve.Continuous,
            Lengths = [(StyleLength.Radius, new Metric.Points(24f))],
        })));
        View box = new View.Layers {
            Key = new Key.Named("smooth"),
            Style = new(StyleRole.Card) { Rules = sheet },
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(20f)), new Sizing.Fixed(new Metric.Points(20f))),
        };
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        LayoutNode laid = Layouts.Arrange(new LayoutPass([], [], shaping, theme.Host.Format, Tier.Panel, 60f), Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel),
            new Key.Named("pane"), box, new SKSize(60f, 60f));
        using Slot<OutlineKey, Outline> outlines = new(static value => value.Dispose());

        LayoutNode smoothed = laid with { Corners = Corners.Validated(24f, 24f, 24f, 24f).ThrowIfFail() };
        Outline.Traced traced = Assert.IsType<Outline.Traced>(Outline.Of(outlines, smoothed, SKRect.Create(20f, 20f), 0f).ThrowIfFail());
        Assert.True(traced.Path.Bounds.Left >= -0.5f && traced.Path.Bounds.Top >= -0.5f);
        Assert.True(traced.Path.Bounds.Right <= 20.5f && traced.Path.Bounds.Bottom <= 20.5f);
    }
}
