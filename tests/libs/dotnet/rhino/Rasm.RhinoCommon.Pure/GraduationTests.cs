using CsCheck;
using Rasm.RhinoCommon.Widgets;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

public sealed class GraduationTests {
    [Fact]
    public void AnExtraDecimalPlaceRefinesTheRulerByOneDecadeWithoutLosingCoarserTicks()
        => Gen.Int[0, 14].Sample(static decimals => {
            ReadoutFormat format = new Rasm.UI.Editing.Quantities.Dimension.Spatial();
            Seq<double> coarse = Graduation.Number(decimals, format).Map(static tick => tick.Step);
            Seq<double> fine = Graduation.Number(decimals + 1, format).Map(static tick => tick.Step);
            Assert.Equal(1d, coarse[0] * Math.Pow(10d, decimals), precision: 12);
            Assert.Equal(10d, coarse[0] / fine[0], precision: 12);
            Assert.All(fine.Zip(fine.Tail), static pair => Assert.True(pair.First < pair.Second && double.IsFinite(pair.Second)));
            Assert.Equal(coarse.TakeWhile(step => step <= fine[^1]), fine.SkipWhile(step => step < coarse[0]));
        });
}
