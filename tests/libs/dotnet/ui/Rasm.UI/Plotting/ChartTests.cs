using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ChartTests {

    [Fact]
    public void DrawnDescribesEachAxisByItsFirstTitledGuide() {
        using Shaping shaping = new();
        HostAppearance host = ThemeTests.Appearance(shaping);
        Chart chart = new(new Series(new Key.Named("s1"), "Series 1", new Figure.Path([new Vector2(0f, 0f), new Vector2(1f, 1f)]))) {
            Plane = PlotPlane.Cartesian.Unit,
            Guides = Some<Seq<Guide>>([
                new Guide(PhysicalAxis.Horizontal) { Title = "Time" },
                new Guide(PhysicalAxis.Vertical) { Edge = Fraction.MinValue, Title = "Temperature" },
                new Guide(PhysicalAxis.Vertical) { Edge = Fraction.MaxValue, Title = "Pressure" },
            ]),
        };

        View drawn = chart.Drawn(new Context(ThemeTests.Solved(host), Phase.Of([]), Tier.Panel, host.Format, 400f));
        ChartDescription description = drawn.Spoken.Chart.IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(Some("Temperature"), description.Axes[1].Title);
    }
}
