using System.Drawing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Analysis;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AnalysisTests {
    private static readonly ColorRamp s_ramp = new ColorRamp.Stepped([
        new RampStop(Css.Red, Fraction.MinValue),
        new RampStop(Css.Blue, Fraction.Clamped(0.5f)),
    ]);

    [Fact]
    public void ADescendingAnalysisScaleClampsAtTheCorrectEndAndLeavesMissingSamplesTransparent() {
        Func<double, Color> color = new ColorScale.Continuous(Scale.Free.Within(7d, -3d), s_ramp).Colors.ThrowIfFail();

        Assert.Equal(Seq(Color.Red, Color.Red, Color.Blue, Color.Blue, Color.Transparent).Map(static shown => shown.ToArgb()),
            Seq(8d, 2.1d, 1.9d, -4d, double.NaN).Map(at => color(at).ToArgb()));
    }
}
