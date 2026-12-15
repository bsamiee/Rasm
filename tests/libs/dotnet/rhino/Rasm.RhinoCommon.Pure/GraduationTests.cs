using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GraduationTests {
    [Fact]
    public void GraduationSeriesAreStrictlyMonotonicWithPositiveDivisions() {
        Seq<Graduation> numbers = Graduation.Number(decimals: 2, span: 100d, new Quantity.Length());
        AssertMonotonic(numbers);
        Assert.Equal(0.01d, numbers[0].Step, precision: 12);
        Assert.True(numbers[^1].Step >= 100d);

        Assert.All(Enum.GetValues<DimensionStyle.AngleDisplayFormat>(), static format => {
            AssertMonotonic(Graduation.Angular(format));
            Seq<Graduation> compass = Graduation.Compass(format);
            AssertMonotonic(compass);
            ReadoutFormat.Named cardinal = Assert.IsType<ReadoutFormat.Named>(compass[^1].Format);
            Assert.Equal(Math.PI / 4d, compass[^1].Step, precision: 12);
            Assert.Equal(["N", "NE", "E", "SE", "S", "SW", "W", "NW"], cardinal.Labels);
        });

        AssertMonotonic(Graduation.Time);
    }

    private static void AssertMonotonic(Seq<Graduation> series) {
        Assert.NotEmpty(series);
        Assert.All(series, static row => {
            Assert.True(double.IsFinite(row.Step) && row.Step > 0d);
            Assert.True(row.Divisions >= 1);
        });
        Assert.All(series.Zip(series.Tail), static pair => Assert.True(pair.Second.Step > pair.First.Step));
    }
}
