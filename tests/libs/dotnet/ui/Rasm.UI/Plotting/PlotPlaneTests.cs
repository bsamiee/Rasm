using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlotPlaneTests {

    [Fact]
    public void PolarAndMappedInvertPointThroughAtAndGuidesInsetTheDataFrame() {
        PlotPlane.Polar polar = new(
            new Axis.Periodic(AxisRange.Validated(0f, 360f).ThrowIfFail(), Grid: 12, Snap: 24),
            Some<Axis>(new Axis.Linear(AxisRange.Validated(0f, 10f).ThrowIfFail())));
        PlotFrame polarFrame = polar.In(SKRect.Create(0f, 0f, 200f, 200f));
        Vector2 sample = new(90f, 6f);
        SKPoint pixel = polarFrame.Point(sample);
        Vector2 recovered = polarFrame.At(pixel).IfNone(static () => throw FailException.ForFailure("expected polar inverse"));
        Assert.Equal(sample.X, recovered.X, precision: 2);
        Assert.Equal(sample.Y, recovered.Y, precision: 2);

        PlotPlane.Mapped mapped = PlotPlane.Mapped.Validated(
            new Axis.Linear(AxisRange.Validated(-10f, 10f).ThrowIfFail()),
            new Axis.Linear(AxisRange.Validated(-5f, 5f).ThrowIfFail()),
            static p => new Vector2(p.X * 2f, p.Y * 3f),
            static p => new Vector2(p.X / 2f, p.Y / 3f),
            static (x, y) => SKRect.Create(x.Low * 2f, y.Low * 3f, MathF.Abs(x.Span) * 2f, MathF.Abs(y.Span) * 3f)).ThrowIfFail();
        PlotFrame mappedFrame = mapped.In(SKRect.Create(0f, 0f, 200f, 100f));
        Vector2 mRecovered = mappedFrame.At(mappedFrame.Point(new Vector2(4f, -2f))).IfNone(static () => throw FailException.ForFailure("expected mapped inverse"));
        Assert.Equal(4f, mRecovered.X, precision: 2);
        Assert.Equal(-2f, mRecovered.Y, precision: 2);

        using Shaping shaping = new();
        HostAppearance host = ThemeTests.Appearance(shaping);
        SolvedTheme solved = ThemeTests.Solved(host);
        View.Plotted plot = new(PlotPlane.Cartesian.Unit) {
            Guides = [new Guide(PhysicalAxis.Horizontal) { Title = "X" }, new Guide(PhysicalAxis.Vertical) { Title = "Y" }],
        };
        LayoutNode laid = Layouts.Arrange(new LayoutPass([], [], shaping, host.Format, Tier.Panel, 300f), Cascade.Root(solved, solved.Over(Tier.Panel, None), Tier.Panel),
            new Key.Named("pane"), plot, new SKSize(300f, 200f));
        Assert.True(laid.Data.Width < laid.Frame.Width);
        Assert.True(laid.Data.Height < laid.Frame.Height);
    }
}
