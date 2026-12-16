using System.Globalization;
using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Plotting;
using Xunit;

namespace Rasm.UI.Tests.Accessibility;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AccessValueTests {

    // --- [FIXTURES]

    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    // --- [SPOKEN]

    [Theory]
    [InlineData(5d, 5d, 5d)]
    [InlineData(7d, 5d, 5d)]
    [InlineData(double.NaN, 0d, 10d)]
    public void RangedSpokenFallsBackToZeroPercentForInvalidRange(double value, double min, double max) {
        AccessValue.Ranged ranged = new(value, min, max);
        string spoken = ranged.Spoken(s_invariant);

        Assert.Equal(0d.ToString("P0", CultureInfo.InvariantCulture), spoken, StringComparer.Ordinal);
    }

    [Fact]
    public void RangedAndPointSpokenFormatDimensionsAndCoordinates() {
        Axis.Linear axis = new(AxisRange.Validated(0f, 100f).ThrowIfFail()) { Dimension = new Dimension.Number(0) { Suffix = " mm" } };
        Assert.Equal("25 mm", new AccessValue.Ranged(axis, 25d).Spoken(s_invariant), StringComparer.Ordinal);
        Assert.Equal("0.5, 0.25", new AccessValue.Point(PlotPlane.Cartesian.Unit, new Vector2(0.5f, 0.25f)).Spoken(s_invariant), StringComparer.Ordinal);
    }
}
