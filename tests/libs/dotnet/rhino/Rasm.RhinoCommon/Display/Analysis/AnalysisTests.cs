using System.Drawing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Analysis;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AnalysisTests {
    [Fact]
    public void ADescendingAnalysisScaleClampsAtTheCorrectEndAndLeavesMissingSamplesTransparent() {
        ColorRamp ramp = new ColorRamp.Stepped([
            new RampStop(Css.Red, Fraction.MinValue),
            new RampStop(Css.Blue, Fraction.MaxValue),
        ]);
        FalseColorScale scale = new(new Interval(7, -3), ramp) { Samples = 2 };
        Func<double, Color> color = scale.Tabulate().ThrowIfFail();

        Assert.Equal(Color.Red.ToArgb(), color(8).ToArgb());
        Assert.Equal(Color.Blue.ToArgb(), color(-4).ToArgb());
        Assert.Equal(Color.Red.ToArgb(), color(2).ToArgb());
        Assert.Equal(Color.Blue.ToArgb(), color(1.9).ToArgb());
        Assert.Equal(0, color(double.NaN).A);
    }
}
