using CsCheck;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GraduationTests {
    [Fact]
    public void DecimalGraduationsBeginAtTheRequestedPrecisionAndRepeatTheOneTwoFiveSeries()
        => Gen.Int[0, 14].Select(Gen.Int[2, 12]).Sample(static (decimals, decades) => {
            ReadoutFormat format = new Notation.Spatial();
            double[] steps = [.. Graduation.Number(decimals, format).Take(3 * decades).Map(static tick => tick.Step)];
            double[] expected = [.. Enumerable.Range(-decimals, decades)
                .SelectMany(static power => new[] { 1d, 2d, 5d }.Select(mantissa => mantissa * Math.Pow(10d, power)))];

            Assert.Equal<double>(expected, steps, static (left, right) => double.Abs(right / left - 1d) < 1e-12);
        });
}
