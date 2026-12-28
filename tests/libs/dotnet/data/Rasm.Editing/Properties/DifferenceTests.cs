using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Xunit;

namespace Rasm.Editing.Tests.Properties;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record Stop(double At, double Value);

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DifferenceTests {
    [Theory]
    [InlineData(1d, 10d)]
    [InlineData(0.8d, 8d)]
    public void AValueItsOwnStateHoldsPastTheLimitArrivesWholeAndStopsThereByAShare(double share, double expected) {
        Property<Stop, double> edge = Property.Of(static (Stop stop) => stop.Value) with { Domain = static _ => new Domain<double>.Measured(Scale.Free.Within(0d, 8d)) };

        Assert.Equal(expected, Assert.Single(edge.Differences(new Stop(0d, 5d), new Stop(0d, 10d))).Over(new Stop(0d, 5d), share).ThrowIfFail().Value);
    }

    [Fact]
    public void ANumberMovesAlongTheCurveOfItsScale() {
        Property<Stop, double> grain = Property.Of(static (Stop stop) => stop.Value) with {
            Domain = static _ => new Domain<double>.Measured(Scale.Free with { Curve = new ScaleCurve.Log() }),
        };

        Difference<Stop> change = Assert.Single(grain.Differences(new Stop(0d, 1e-4d), new Stop(0d, 1e-3d)));

        Assert.Equal(5e-3d * double.Sqrt(10d), change.Over(new Stop(0d, 5e-3d), 0.5d).ThrowIfFail().Value, 1e-12d);
    }
}
