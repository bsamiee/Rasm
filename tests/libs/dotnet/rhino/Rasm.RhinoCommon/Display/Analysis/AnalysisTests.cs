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
    ]) { Over = Some(Css.White) };

    [Fact]
    public void AScaleColorsBothSidesOfItsRangeAndLeavesMissingValuesTransparent() {
        Func<double, Color> color = new ColorScale.Continuous(Scale.Free.Within(-3d, 7d), s_ramp).Colors.ThrowIfFail();

        Assert.Equal(Color.Red.ToArgb(), color(-4d).ToArgb());
        Assert.Equal(Color.Red.ToArgb(), color(1.9d).ToArgb());
        Assert.Equal(Color.Blue.ToArgb(), color(7d).ToArgb());
        Assert.Equal(Color.White.ToArgb(), color(7.1d).ToArgb());
        Assert.Equal(0, color(double.NaN).A);
    }

    [Fact]
    public void AMeasureEqualEverywhereStillGetsAColor()
        => Assert.Equal(Color.Blue.ToArgb(), new ColorScale.Continuous(Scale.Free, s_ramp).Fitted(new Interval(4d, 4d)).Colors.ThrowIfFail()(4.1d).ToArgb());
}
